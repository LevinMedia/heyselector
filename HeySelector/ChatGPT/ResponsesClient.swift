import Foundation

/// Calls the Responses API with the user's ChatGPT plan.
///
/// The plan route requires `store: false` and `stream: true`, full context in `input`
/// on every request, and treats a request as successful only after `response.completed`.
@MainActor
struct ResponsesClient {
    let auth: ChatGPTAuth

    struct FunctionCall {
        let name: String
        let arguments: String
        /// Ties a tool's output back to this call on the next request.
        var callID: String = ""

        /// The call as an input item, to replay it alongside its output.
        var inputItem: [String: Any] {
            ["type": "function_call", "call_id": callID, "name": name, "arguments": arguments]
        }

        func output(_ text: String) -> [String: Any] {
            ["type": "function_call_output", "call_id": callID, "output": text]
        }
    }

    struct Output {
        var text = ""
        var calls: [FunctionCall] = []
        /// Web pages the answer cites (from web search). OpenAI requires showing these as clickable links.
        var citations: [Source] = []
    }

    /// Live progress while a response streams in.
    enum Event {
        case text(String)          // the reply so far
        case searching             // a web search started
        case searched(String)      // a web search finished, with its query
        case callingTool(String)   // the model started a function call (its name)
        case toolArguments(String) // the function call's arguments so far (partial JSON)
        case thinking(String)      // the model's reasoning summary so far (this part)
    }

    /// Set once the plan route rejects reasoning summaries, so later requests don't ask again.
    @MainActor static var summariesUnsupported = false

    /// The hosted web search tool. The plan route allows it depending on model and account policy.
    static let webSearchTool: [String: Any] = ["type": "web_search"]

    enum Failure: LocalizedError {
        case http(status: Int, code: String?, message: String)
        case failed(code: String?, message: String?)
        case incomplete(reason: String?)
        case streamEnded

        var code: String? {
            switch self {
            case .http(_, let code, _), .failed(let code, _): code
            default: nil
            }
        }

        /// A 400 about the reasoning settings: this model or plan doesn't take reasoning summaries.
        var rejectsSummaries: Bool {
            guard case .http(let status, let code, let message) = self, status == 400 else { return false }
            let text = (message + " " + (code ?? "")).lowercased()
            return text.contains("reasoning") || text.contains("summary")
        }

        var isUsageLimit: Bool {
            code == "subscription_sharing_usage_limit_exceeded"
        }

        var errorDescription: String? {
            switch code {
            case "subscription_sharing_usage_limit_exceeded":
                return "You've reached a ChatGPT usage limit. Check Manage usage in ChatGPT settings."
            case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
                return "ChatGPT couldn't check your plan usage right now. Try again in a moment."
            case "subscription_sharing_user_not_eligible":
                return "This ChatGPT account or workspace can't use its plan in other apps. Plan usage needs ChatGPT Go, Plus, or Pro."
            default:
                break
            }
            switch self {
            case .http(let status, let code, let message):
                return "ChatGPT request failed (\(code ?? "HTTP \(status)")). \(message)"
            case .failed(let code, let message):
                return "ChatGPT couldn't finish (\(code ?? "error")). \(message ?? "")"
            case .incomplete(let reason):
                return "ChatGPT stopped early (\(reason ?? "incomplete")). Try again."
            case .streamEnded:
                return "The connection to ChatGPT dropped before it finished. Try again."
            }
        }
    }

    /// Runs the request with web search added. If the plan route won't allow web search for this
    /// account or model, retries without it and reports `searched: false`.
    func createWithWebSearch(model: String, instructions: String, input: [[String: Any]],
                             tools: [[String: Any]],
                             onEvent: (Event) -> Void = { _ in }) async throws -> (output: Output, searched: Bool) {
        do {
            let output = try await create(model: model, instructions: instructions, input: input,
                                          tools: tools + [Self.webSearchTool], onEvent: onEvent)
            return (output, true)
        } catch let failure as Failure where failure.code == "subscription_sharing_unsupported_capability" {
            let output = try await create(model: model, instructions: instructions, input: input,
                                          tools: tools, onEvent: onEvent)
            return (output, false)
        }
    }

    func create(model: String, instructions: String, input: [[String: Any]], tools: [[String: Any]],
                onEvent: (Event) -> Void = { _ in }) async throws -> Output {
        let summaries = await !Self.summariesUnsupported
        do {
            return try await create(model: model, instructions: instructions, input: input, tools: tools,
                                    summaries: summaries, onEvent: onEvent)
        } catch let failure as Failure where summaries && failure.rejectsSummaries {
            // The model or plan doesn't take reasoning summaries: carry on without them.
            turnLog("reasoning summaries rejected; retrying without")
            await MainActor.run { Self.summariesUnsupported = true }
            return try await create(model: model, instructions: instructions, input: input, tools: tools,
                                    summaries: false, onEvent: onEvent)
        }
    }

    private func create(model: String, instructions: String, input: [[String: Any]], tools: [[String: Any]],
                        summaries: Bool, onEvent: (Event) -> Void) async throws -> Output {
        let token = try await auth.validAccessToken()
        var request = URLRequest(url: URL(string: "\(ChatGPTAuth.resource)/responses")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": input,
            "tools": tools,
            "store": false,
            "stream": true,
        ]
        // Short summaries of what the model is thinking about, shown while it works.
        if summaries { body["reasoning"] = ["summary": "auto"] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let sent = Date()
        func at() -> String { String(format: "%5.1fs", Date().timeIntervalSince(sent)) }
        turnLog("request: \(model), \(input.count) input items, tools \(tools.compactMap { $0["name"] as? String ?? $0["type"] as? String })")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        turnLog("\(at()) HTTP \(status)")
        var sawText = false
        var arguments = ""
        var thought = ""
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            let failure = Self.httpFailure(status: status, body: body)
            if status == 401 { auth.noteRejected(failure.code ?? "HTTP 401") }
            throw failure
        }

        var output = Output()
        var completed = false
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let event = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let type = event["type"] as? String
            else { continue }

            switch type {
            case "response.output_text.delta":
                if !sawText { sawText = true; turnLog("\(at()) first text") }
                output.text += event["delta"] as? String ?? ""
                onEvent(.text(output.text))
            case "response.web_search_call.in_progress", "response.web_search_call.searching":
                onEvent(.searching)
            case "response.output_item.added":
                if let item = event["item"] as? [String: Any] {
                    turnLog("\(at()) started \(item["type"] as? String ?? "?") \(item["name"] as? String ?? "")")
                }
                if let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" {
                    arguments = ""
                    onEvent(.callingTool(item["name"] as? String ?? ""))
                }
            case "response.reasoning_summary_part.added":
                thought = ""
            case "response.reasoning_summary_text.delta":
                thought += event["delta"] as? String ?? ""
                onEvent(.thinking(thought))
            case "response.function_call_arguments.delta":
                arguments += event["delta"] as? String ?? ""
                onEvent(.toolArguments(arguments))
            case "response.output_item.done":
                if let item = event["item"] as? [String: Any] {
                    let detail = ((item["action"] as? [String: Any])?["query"] as? String).map { "\"\($0)\"" }
                        ?? (item["arguments"] as? String).map { "\($0.count) chars of arguments" } ?? ""
                    turnLog("\(at()) finished \(item["type"] as? String ?? "?") \(item["name"] as? String ?? "") \(detail)")
                }
                if let call = Self.functionCall(from: event["item"]) { output.calls.append(call) }
                if let item = event["item"] as? [String: Any], item["type"] as? String == "web_search_call" {
                    let action = item["action"] as? [String: Any]
                    onEvent(.searched(action?["query"] as? String ?? ""))
                }
            case "response.completed":
                completed = true
                let usage = (event["response"] as? [String: Any])?["usage"] as? [String: Any]
                let reasoning = (usage?["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] ?? "?"
                turnLog("\(at()) completed: output tokens \(usage?["output_tokens"] ?? "?"), reasoning tokens \(reasoning), input tokens \(usage?["input_tokens"] ?? "?")")
                if let items = (event["response"] as? [String: Any])?["output"] as? [Any] {
                    if output.calls.isEmpty { output.calls = items.compactMap(Self.functionCall(from:)) }
                    output.citations = Self.citations(in: items)
                }
            case "response.failed":
                let error = (event["response"] as? [String: Any])?["error"] as? [String: Any]
                throw Failure.failed(code: error?["code"] as? String, message: error?["message"] as? String)
            case "response.incomplete":
                let details = (event["response"] as? [String: Any])?["incomplete_details"] as? [String: Any]
                throw Failure.incomplete(reason: details?["reason"] as? String)
            case "error":
                let nested = event["error"] as? [String: Any]
                throw Failure.failed(code: event["code"] as? String ?? nested?["code"] as? String,
                                     message: event["message"] as? String ?? nested?["message"] as? String)
            default:
                break
            }
        }
        guard completed else { throw Failure.streamEnded }
        return output
    }

    /// `url_citation` annotations on the message text, de-duplicated by URL.
    private static func citations(in items: [Any]) -> [Source] {
        var found: [Source] = []
        for case let item as [String: Any] in items where item["type"] as? String == "message" {
            for case let part as [String: Any] in item["content"] as? [Any] ?? [] {
                for case let note as [String: Any] in part["annotations"] as? [Any] ?? []
                where note["type"] as? String == "url_citation" {
                    if let url = note["url"] as? String,
                       let source = Source(title: note["title"] as? String ?? "", url: url),
                       !found.contains(where: { $0.url == source.url }) {
                        found.append(source)
                    }
                }
            }
        }
        return found
    }

    private static func functionCall(from item: Any?) -> FunctionCall? {
        guard let item = item as? [String: Any],
              item["type"] as? String == "function_call",
              let name = item["name"] as? String,
              let arguments = item["arguments"] as? String
        else { return nil }
        return FunctionCall(name: name, arguments: arguments, callID: item["call_id"] as? String ?? "")
    }

    private static func httpFailure(status: Int, body: Data) -> Failure {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        if let error = json?["error"] as? [String: Any] {
            return .http(status: status, code: error["code"] as? String, message: error["message"] as? String ?? "")
        }
        if let detail = json?["detail"] as? String {
            return .http(status: status, code: nil, message: detail)
        }
        return .http(status: status, code: nil, message: String(decoding: body.prefix(300), as: UTF8.self))
    }
}
