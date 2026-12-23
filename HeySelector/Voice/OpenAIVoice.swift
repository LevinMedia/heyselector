import Foundation
import Observation

/// OpenAI text-to-speech with the user's own API key: optional, bring-your-own, billed to their
/// OpenAI account (no server, no developer-paid bill). Only the speaking uses it; listening stays
/// on the phone and the thinking stays on the ChatGPT plan. OpenAI is the only voice: without a key,
/// or when it can't speak (bad key, no credit, no network), the reply shows on screen instead.
///
/// The key lives only in the Keychain. It's never logged, shown in full, or saved anywhere else.
@MainActor
@Observable
final class OpenAIVoice {
    static let shared = OpenAIVoice()

    /// The only model the speech endpoint takes that supports style instructions. OpenAI has
    /// deprecated every speech-endpoint model and says they shut down on January 6, 2027, pointing
    /// new work at `gpt-realtime-2.1-mini` on the Realtime API. Moving there only changes `stream`.
    nonisolated static let model = "gpt-4o-mini-tts"
    /// OpenAI's voices for this model, its two recommended ones first.
    static let voices = ["marin", "cedar", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage",
                         "shimmer", "verse", "alloy"]
    static let voiceKey = "openAIVoice"
    static let defaultVoice = "marin"

    /// How the selector sounds. Its own voice, never an imitation accent or patois (see the spec).
    nonisolated static let instructions = """
        You're a selector, the person behind the decks picking the records, talking to a friend \
        between tracks. Relaxed, confident and unhurried: warm, low-key, a little dry, sure of the \
        music without hyping it. Speak natural, clear, conversational English in your own voice. \
        No accent or patois, and no radio-announcer voice. Keep short lines casual and crisp.
        """

    enum KeyStatus: Equatable {
        case none
        case checking
        case working
        /// Saved, but the last request failed (bad key, no credit). Voice shows replies on screen until it's fixed.
        case problem(String)
    }

    private(set) var status: KeyStatus
    /// The saved key as "••••ab12", for display.
    private(set) var maskedKey: String?
    @ObservationIgnored private var warming: Task<Void, Never>?
    /// After an auth or billing error, stop trying until the key changes (each try would add delay).
    @ObservationIgnored private var suspended = false

    private static let account = "openai.api-key"

    private init() {
        Self.removeOldVoices()
        let key = Keychain.string(for: Self.account)
        maskedKey = key.map(Self.mask)
        status = key == nil ? .none : .working
    }

    static var voice: String {
        let chosen = UserDefaults.standard.string(forKey: voiceKey) ?? defaultVoice
        return voices.contains(chosen) ? chosen : defaultVoice
    }

    /// The key, if one is saved and hasn't been rejected.
    var usableKey: String? {
        guard !suspended else { return nil }
        return Keychain.string(for: Self.account)
    }

    var hasKey: Bool { maskedKey != nil }

    // MARK: - Saving the key

    /// Checks the key with one free request (listing models), and saves it only if OpenAI accepts it.
    func save(_ raw: String) async {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        status = .checking
        do {
            try await Self.check(key)
            guard Keychain.set(key, for: Self.account) else {
                status = .problem("Couldn't save the key to the Keychain.")
                return
            }
            maskedKey = Self.mask(key)
            suspended = false
            status = .working
            warmLines()
        } catch {
            // A rejected key is never saved, so it can't replace one that works.
            status = .problem((error as? OpenAIError)?.message ?? "Couldn't reach OpenAI. Check your connection and try again.")
        }
    }

    func remove() {
        Keychain.delete(Self.account)
        maskedKey = nil
        suspended = false
        status = .none
    }

    /// Called when a speech request fails. Auth and billing problems pause OpenAI voice until the
    /// key changes; network trouble doesn't.
    func report(_ error: Error) {
        guard let error = error as? OpenAIError, error.isAccountProblem else { return }
        suspended = true
        status = .problem(error.message)
    }

    /// Frees the space the earlier on-device voices used (Qwen3-TTS, Kokoro) and their saved lines.
    /// OpenAI is the only voice now.
    private static func removeOldVoices() {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        for path in ["Kokoro", "huggingface/models/argmaxinc/ttskit-coreml"] {
            try? fm.removeItem(at: documents.appendingPathComponent(path))
        }
        for path in ["NeuralLines", "NeuralLines-v2", "NeuralLines-v3", "VoiceLines"] {
            try? fm.removeItem(at: caches.appendingPathComponent(path))
        }
        let lines = caches.appendingPathComponent("VoiceLines-2")
        for folder in (try? fm.contentsOfDirectory(atPath: lines.path)) ?? [] where !folder.hasPrefix("openai-") {
            try? fm.removeItem(at: lines.appendingPathComponent(folder))
        }
        for key in ["neuralVoiceModelFolder", "kokoroVoice"] { UserDefaults.standard.removeObject(forKey: key) }
    }

    private static func mask(_ key: String) -> String {
        "\u{2022}\u{2022}\u{2022}\u{2022}" + key.suffix(4)
    }

    private nonisolated static func check(_ key: String) async throws {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw OpenAIError(status: status, body: data) }
    }

    // MARK: - Speaking

    /// Streams speech for `text` as 24 kHz mono samples, handing each ~0.1 s to `onAudio` as it
    /// arrives (`onAudio` returns false to stop). Throws before any audio if OpenAI refuses.
    nonisolated static func stream(_ text: String, voice: String, key: String,
                                   onAudio: @escaping @Sendable ([Float]) -> Bool) async throws {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/speech")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "input": String(text.prefix(4000)),
            "voice": voice,
            "instructions": instructions,
            // Raw 24 kHz 16-bit little-endian mono, streamed as it's generated.
            "response_format": "pcm",
        ])
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes where body.count < 4096 { body.append(byte) }
            throw OpenAIError(status: status, body: body)
        }
        var pending = Data()
        pending.reserveCapacity(4800)
        for try await byte in bytes {
            pending.append(byte)
            if pending.count >= 4800 { // 0.1 s
                if !onAudio(samples(from: pending)) { return }
                pending.removeAll(keepingCapacity: true)
            }
        }
        if pending.count >= 2, !onAudio(samples(from: pending)) { return }
    }

    private nonisolated static func samples(from data: Data) -> [Float] {
        let count = data.count / 2
        return data.withUnsafeBytes { raw in
            (0..<count).map { i in Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
    }

    // MARK: - Fixed lines

    /// Renders the acknowledgements and cues once per voice and saves them (at normal speed; the
    /// speed sliders stretch them on playback), so they play instantly and cost nothing after that.
    func warmLines() {
        guard warming == nil, usableKey != nil else { return }
        warming = Task { [weak self] in
            let voice = Self.voice
            let lines = Affirmation.lines + VoiceCue.allCases.map(\.text)
            for line in lines where VoiceLines.cached(line, in: Self.linesFolder(voice)) == nil {
                guard let key = self?.usableKey else { break }
                do {
                    let audio = try await Self.render(line, voice: voice, key: key)
                    VoiceLines.store(audio, line, in: Self.linesFolder(voice))
                } catch {
                    self?.report(error)
                    break
                }
            }
            self?.warming = nil
        }
    }

    /// A whole line as samples, trimmed of silence at both ends.
    nonisolated static func render(_ text: String, voice: String, key: String) async throws -> [Float] {
        let collected = SampleCollector()
        try await stream(text, voice: voice, key: key) { samples in
            collected.append(samples)
            return true
        }
        return trimmed(collected.samples, rate: 24_000)
    }

    /// Cuts silence off both ends of a rendered line: anything quieter than a fraction of its
    /// loudest moment, keeping a few milliseconds and short fades so nothing clicks.
    nonisolated static func trimmed(_ samples: [Float], rate: Double) -> [Float] {
        let window = Int(rate * 0.02)
        guard samples.count > window * 4 else { return samples }
        let levels = stride(from: 0, to: samples.count - window, by: window).map { start -> Float in
            let slice = samples[start..<(start + window)]
            return sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(window))
        }
        guard let peak = levels.max(), peak > 0 else { return samples }
        let floor = peak * 0.08
        guard let first = levels.firstIndex(where: { $0 > floor }),
              let last = levels.lastIndex(where: { $0 > floor }) else { return samples }
        let pad = Int(rate * 0.03)
        let start = max(0, first * window - pad)
        let end = min(samples.count, (last + 1) * window + pad)
        var line = Array(samples[start..<end])
        let fade = min(Int(rate * 0.01), line.count / 4)
        for i in 0..<fade {
            let gain = Float(i) / Float(fade)
            line[i] *= gain
            line[line.count - 1 - i] *= gain
        }
        return line
    }

    /// Where a voice's saved lines go.
    static func linesFolder(_ voice: String) -> String { "openai-\(voice)" }

    /// A saved line in the current voice, if there is one.
    func cached(_ text: String) -> [Float]? {
        guard usableKey != nil else { return nil }
        return VoiceLines.cached(text, in: Self.linesFolder(Self.voice))
    }
}

/// A failed OpenAI request, with a message fit to show (never echoing the key back: OpenAI's own
/// message for a bad key includes part of it).
struct OpenAIError: Error {
    let status: Int
    let code: String?
    let message: String

    init(status: Int, body: Data) {
        self.status = status
        let error = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["error"] as? [String: Any]
        let code = error?["code"] as? String ?? error?["type"] as? String
        self.code = code
        switch (status, code) {
        case (401, _):
            message = "OpenAI didn't accept that key. Check it was copied in full, or create a new one."
        case (_, "insufficient_quota"):
            message = "Your OpenAI account is out of API credit. Add credit at platform.openai.com/settings/organization/billing."
        case (403, _):
            message = "That key isn't allowed to use OpenAI's voices. Check the key's project permissions."
        case (429, _):
            message = "OpenAI is rate-limiting this key right now. It'll try again shortly."
        default:
            message = "OpenAI returned an error (HTTP \(status)\(code.map { ", \($0)" } ?? ""))."
        }
    }

    /// Problems a retry won't fix until the key or account changes.
    var isAccountProblem: Bool { status == 401 || status == 403 || code == "insufficient_quota" }
}

/// Saved renderings of the fixed lines (acknowledgements, cues), per voice, in Caches.
@MainActor
enum VoiceLines {
    private static var memory: [String: [Float]] = [:]

    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("VoiceLines-2")
    }

    static func file(_ text: String, in folder: String) -> URL {
        let name = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return root.appendingPathComponent(folder).appendingPathComponent(String(name) + ".f32")
    }

    static func cached(_ text: String, in folder: String) -> [Float]? {
        let url = file(text, in: folder)
        if let audio = memory[url.path] { return audio }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let audio = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        memory[url.path] = audio
        return audio
    }

    static func store(_ samples: [Float], _ text: String, in folder: String) {
        guard !samples.isEmpty else { return }
        let url = file(text, in: folder)
        memory[url.path] = samples
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? samples.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: url)
    }
}

/// Collects streamed audio from a background thread.
final class SampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Float] = []
    var samples: [Float] { lock.withLock { stored } }
    func append(_ more: [Float]) { lock.withLock { stored.append(contentsOf: more) } }
}
