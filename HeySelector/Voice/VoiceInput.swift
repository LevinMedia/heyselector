import AVFoundation
import Foundation
import WhisperKit

/// Whisper running on the phone through WhisperKit. The model downloads once on first use,
/// then loads from disk. Audio never leaves the device; only the transcript is sent on.
@MainActor
final class WhisperTranscriber {
    static let shared = WhisperTranscriber()

    /// English-only base model: quick on iPhone and good with music names. ~145 MB.
    private static let variant = "openai_whisper-base.en"
    private static let folderKey = "whisperModelFolder"

    private var pipe: WhisperKit?
    private var loading: Task<WhisperKit, Error>?

    var isReady: Bool { pipe != nil }

    /// Downloads (first time only) and loads the model. `onProgress` reports 0...1 while downloading.
    func prepare(onProgress: @escaping @MainActor (Double) -> Void) async throws {
        if pipe != nil { return }
        if let loading {
            pipe = try await loading.value
            return
        }
        let task = Task<WhisperKit, Error> {
            var folder = UserDefaults.standard.string(forKey: Self.folderKey)
            if let saved = folder, !FileManager.default.fileExists(atPath: saved) { folder = nil }
            if folder == nil {
                let url = try await WhisperKit.download(variant: Self.variant) { progress in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor in onProgress(fraction) }
                }
                folder = url.path
                UserDefaults.standard.set(url.path, forKey: Self.folderKey)
            }
            let config = WhisperKitConfig(modelFolder: folder, verbose: false, logLevel: .error,
                                          prewarm: true, load: true, download: false)
            return try await WhisperKit(config)
        }
        loading = task
        defer { loading = nil }
        pipe = try await task.value
    }

    /// Transcribes 16 kHz mono samples. Returns nil when Whisper heard nothing meaningful.
    func transcribe(_ samples: [Float]) async throws -> String? {
        guard let pipe else { throw AppError("Voice isn't ready yet.") }
        let options = DecodingOptions(task: .transcribe, language: "en", skipSpecialTokens: true,
                                      withoutTimestamps: true)
        let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
        return Self.clean(results.map(\.text).joined(separator: " "))
    }

    /// Strips Whisper's non-speech tags and its classic phantom phrases on near-silence.
    private static func clean(_ raw: String) -> String? {
        var text = raw.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)"#, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let phantom = ["", ".", "you", "thank you.", "thanks for watching!", "thank you for watching."]
        return phantom.contains(text.lowercased()) ? nil : text
    }
}

/// Captures the mic as 16 kHz mono floats for Whisper and reports a live level for the UI
/// and for detecting when the user stops talking.
final class MicRecorder: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!

    /// Called on the audio thread with the RMS level of each buffer.
    var onLevel: (@Sendable (Float) -> Void)?

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw AppError("The microphone format isn't supported.")
        }
        lock.withLock { samples.removeAll() }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Everything captured since `start` (or the last `reset`).
    func take() -> [Float] {
        lock.withLock { samples }
    }

    func reset() {
        lock.withLock { samples.removeAll() }
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
        guard !chunk.isEmpty else { return }
        let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
        lock.withLock { samples.append(contentsOf: chunk) }
        onLevel?(rms)
    }
}
