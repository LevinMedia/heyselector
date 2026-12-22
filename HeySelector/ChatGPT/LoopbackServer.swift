import Foundation
import Network

/// A one-shot HTTP listener on 127.0.0.1 that receives the OAuth redirect.
///
/// OpenAI's Sign in with ChatGPT only redirects to an HTTP loopback address, so the
/// app runs this listener while the sign-in sheet is open. The sheet is shown inside
/// the app (not in the Safari app), so HeySelector stays in the foreground and the
/// listener stays alive.
/// All mutable state is touched only on `queue`, which is why it's marked `@unchecked Sendable`.
final class LoopbackServer: @unchecked Sendable {
    static let callbackPath = "/auth/callback"

    private let queue = DispatchQueue(label: "com.levinmedia.heyselector.loopback")
    private var listener: NWListener?
    private var waiter: CheckedContinuation<URLComponents, Error>?
    private var pendingResult: Result<URLComponents, Error>?

    /// Starts listening, preferring OpenAI's documented port 1455, and returns the bound port.
    func start(preferredPort: UInt16 = 1455) async throws -> UInt16 {
        do {
            return try await listen(on: preferredPort)
        } catch {
            return try await listen(on: 0)
        }
    }

    /// Waits for the browser to hit the callback path, returning its URL components.
    func waitForCallback() async throws -> URLComponents {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let result = self.pendingResult {
                    self.pendingResult = nil
                    continuation.resume(with: result)
                } else {
                    self.waiter = continuation
                }
            }
        }
    }

    /// Ends a pending wait with an error, for example when the user closes the sheet.
    func fail(_ error: Error) {
        queue.async { self.deliver(.failure(error)) }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func listen(on port: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }

        return try await withCheckedThrowingContinuation { continuation in
            // Only touched on `queue`, where state updates are delivered.
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    self?.listener = listener
                    continuation.resume(returning: listener.port?.rawValue ?? port)
                case .failed(let error):
                    once.done = true
                    listener.cancel()
                    continuation.resume(throwing: error)
                case .cancelled:
                    once.done = true
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let requestLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = requestLine.split(separator: " ")

            var status = "404 Not Found"
            var body = "Not found"
            if parts.count >= 2, parts[0] == "GET",
               let components = URLComponents(string: "http://127.0.0.1" + parts[1]),
               components.path == Self.callbackPath {
                status = "200 OK"
                body = Self.successPage
                self.deliver(.success(components))
            }

            let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// Must be called on `queue`.
    private func deliver(_ result: Result<URLComponents, Error>) {
        if let waiter {
            self.waiter = nil
            waiter.resume(with: result)
        } else if pendingResult == nil {
            pendingResult = result
        }
    }

    private static let successPage = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">\
    <title>HeySelector</title></head><body style="font-family:-apple-system;background:#000;color:#fff;\
    display:flex;align-items:center;justify-content:center;height:90vh;margin:0">\
    <p>Connected. Returning to HeySelector…</p></body></html>
    """
}
