import AVFoundation
import Foundation
import Speech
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
            var folder = ModelLocation.load(key: Self.folderKey)
            if folder == nil {
                let url = try await WhisperKit.download(variant: Self.variant) { progress in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor in onProgress(fraction) }
                }
                folder = url.path
                ModelLocation.save(url, key: Self.folderKey)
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

/// Remembers where a downloaded model lives, relative to the app's home folder. iOS moves the
/// app's container (and with it every absolute path) when the app is updated, so an absolute
/// path saved last version points nowhere and the model would download all over again.
enum ModelLocation {
    static func save(_ url: URL, key: String) {
        UserDefaults.standard.set(relative(url.path), forKey: key)
    }

    /// The model's folder if it's still on disk.
    static func load(key: String) -> String? {
        guard let stored = UserDefaults.standard.string(forKey: key) else { return nil }
        let path = NSHomeDirectory() + "/" + relative(stored)
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// The part of a path inside the app's home folder ("Documents/…"). Also converts the
    /// absolute paths earlier versions saved.
    private static func relative(_ path: String) -> String {
        let home = NSHomeDirectory() + "/"
        if path.hasPrefix(home) { return String(path.dropFirst(home.count)) }
        for marker in ["/Documents/", "/Library/"] {
            if let range = path.range(of: marker) { return String(path[path.index(after: range.lowerBound)...]) }
        }
        return path
    }
}

/// Apple's speech recognizer, on-device only, used while Whisper is still downloading so voice
/// works the first time it's opened. Audio never leaves the phone either way.
@MainActor
enum AppleTranscriber {
    static let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    /// True when on-device recognition is available and the user allowed it.
    static var isAvailable: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
            && recognizer?.supportsOnDeviceRecognition == true
            && recognizer?.isAvailable == true
    }

    /// Asks for speech recognition permission if it hasn't been asked yet.
    static func authorize() async {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined,
              recognizer?.supportsOnDeviceRecognition == true else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { _ in done.resume() }
        }
    }

    /// Transcribes 16 kHz mono samples. Returns nil when nothing was recognized.
    static func transcribe(_ samples: [Float]) async -> String? {
        guard isAvailable, let recognizer, !samples.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData?[0].update(from: source.baseAddress!, count: samples.count)
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.shouldReportPartialResults = false
        request.append(buffer)
        request.endAudio()

        let text: String? = await withCheckedContinuation { continuation in
            let once = Once()
            recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    once.run { continuation.resume(returning: result.bestTranscription.formattedString) }
                } else if error != nil {
                    once.run { continuation.resume(returning: nil) }
                }
            }
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Transcribes the user's turn live, on the device, while they talk, so voice mode can tell
/// whether they sound finished when they pause. Only the words are kept, never the audio.
final class LiveTranscriber: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latest = ""
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    /// The words so far this turn.
    var text: String { lock.withLock { latest } }

    /// Starts a new turn. Does nothing if on-device recognition isn't available.
    @MainActor
    func start() {
        stop()
        guard AppleTranscriber.isAvailable, let recognizer = AppleTranscriber.recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        let task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let self, let result else { return }
            let words = result.bestTranscription.formattedString
            self.lock.withLock { if self.request === request { self.latest = words } }
        }
        lock.withLock {
            self.request = request
            self.task = task
            latest = ""
        }
    }

    /// Feeds 16 kHz mono audio (from the audio thread).
    func append(_ samples: [Float]) {
        guard let request = lock.withLock({ self.request }), !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        request.append(buffer)
    }

    func stop() {
        let (request, task) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            defer { self.request = nil; self.task = nil }
            return (self.request, self.task)
        }
        request?.endAudio()
        task?.cancel()
    }
}

/// Decides how long a pause has to be before the user's turn is over, from how their words end.
enum TurnEnd {
    /// Seconds of silence that end the turn.
    static func pause(after text: String) -> TimeInterval {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        guard let last = words.last else { return 1.1 }
        if trailing.contains(last) { return 2.4 }   // "…with some", "…and um": still going
        if words.count < 3 { return 1.1 }           // "Hey", "Okay so": could go either way
        return 0.7                                  // sounds like a whole thought
    }

    /// Words a finished request almost never ends on.
    private static let trailing: Set<String> = [
        "and", "or", "but", "so", "because", "cause", "with", "without", "the", "a", "an", "of", "to", "for",
        "from", "into", "onto", "by", "about", "like", "um", "uh", "er", "hmm", "some", "any", "my", "your",
        "our", "their", "his", "her", "that", "which", "who", "then", "maybe", "kind", "sort", "also", "plus",
        "more", "less", "really", "just", "very", "i", "i'm", "we", "it's", "is", "are", "was", "were", "be",
        "can", "could", "would", "should", "will", "if", "when", "where", "than", "as", "at", "in", "on",
        "something", "somebody", "this", "those", "these", "make", "play", "give", "find", "get", "put",
    ]
}

/// Runs a closure at most once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        if first { body() }
    }
}

/// The mic and the selector's voice on one audio engine. With voice processing on, the phone
/// cancels the selector's own voice from the mic (like a phone call), so the user can talk
/// over it. The mic runs for the whole session; samples are kept only while capturing.
final class VoiceAudio: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    /// Slows or speeds speech without changing its pitch (the neural voice has no speed of its own).
    private let stretch = AVAudioUnitTimePitch()
    private let lock = NSLock()
    private var samples: [Float] = []
    /// The last few seconds of audio, so a turn that starts by talking over the selector keeps its
    /// first word, and "Hey Selector, play…" said in one breath keeps everything after the wake phrase.
    private var preroll: [Float] = []
    private static let prerollLimit = 64_000 // 4 s at 16 kHz
    private var capturing = false
    private var speech: SpeechJob?

    private let micFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                          channels: 1, interleaved: false)!
    /// 24 kHz: the rate both OpenAI's and the on-device voice produce.
    private let speakerFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000,
                                              channels: 1, interleaved: false)!

    /// True when echo cancellation is on, so it's safe to listen while speaking.
    private(set) var echoCancelled = false
    /// True when voice processing was asked for and is on (it's what can duck other audio).
    var voiceProcessing: Bool { echoCancelled }
    /// The mic's spectrum (the user talking) and the output's (the selector talking), for the LED analyzer.
    let micSpectrum = SpectrumAnalyzer(bands: LEDSpectrum.columns)
    let outputSpectrum = SpectrumAnalyzer(bands: LEDSpectrum.columns)
    /// Called on the audio thread with the RMS level of each mic buffer.
    var onLevel: (@Sendable (Float) -> Void)?
    /// Called on the audio thread with every 16 kHz mono mic chunk (the wake listener's feed).
    var onSamples: (@Sendable ([Float]) -> Void)? {
        get { lock.withLock { sampleSink } }
        set { lock.withLock { sampleSink = newValue } }
    }
    private var sampleSink: (@Sendable ([Float]) -> Void)?

    /// Starts the mic. Voice processing (echo cancellation) is on unless turned off; with it on,
    /// `otherAudioDucking` sets how far it lowers other audio, like the music (system default if nil).
    func start(voiceProcessing: Bool = true,
               otherAudioDucking: AVAudioVoiceProcessingOtherAudioDuckingConfiguration.Level? = nil) throws {
        let input = engine.inputNode
        echoCancelled = voiceProcessing
            && (try? input.setVoiceProcessingEnabled(true)) != nil && input.isVoiceProcessingEnabled
        if echoCancelled, let otherAudioDucking { setOtherAudioDucking(otherAudioDucking) }
        engine.attach(player)
        engine.attach(stretch)
        engine.connect(player, to: stretch, format: speakerFormat)
        engine.connect(stretch, to: engine.mainMixerNode, format: speakerFormat)
        // What actually comes out of the speaker, in time with playback, for the analyzer.
        let output = outputSpectrum
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let data = buffer.floatChannelData?[0] else { return }
            output.add(Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength))),
                       sampleRate: buffer.format.sampleRate)
        }
        try installTapAndRun()
        // A route or format change (voice processing settling, Bluetooth, a call ending) stops the
        // engine. Pick the mic back up on whatever the route is now.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.wanted else { return }
            voiceLog("engine configuration changed, running=\(self.engine.isRunning); restarting")
            do { try self.installTapAndRun() } catch { voiceLog("restart failed: \(error.localizedDescription)") }
            // A line was being spoken: the restart stopped its player, so pick it back up.
            if self.lock.withLock({ self.speech != nil }) {
                voiceLog("resuming speech after the engine restart")
                self.player.play()
            }
        }
        if !engine.isRunning {
            // Seen on device: start() returns but the engine has already stopped. Try once more.
            voiceLog("engine stopped right after starting; retrying")
            try installTapAndRun()
            voiceLog("after retry running=\(engine.isRunning)")
        }
    }

    /// Restarts the engine if it stopped on its own while it's still wanted. True if it's running.
    @discardableResult
    func ensureRunning() -> Bool {
        guard wanted, !engine.isRunning else { return engine.isRunning }
        voiceLog("engine found stopped; restarting")
        do { try installTapAndRun() } catch { voiceLog("restart failed: \(error.localizedDescription)") }
        return engine.isRunning
    }

    /// True between start and stop, so a configuration change restarts the engine only while it's wanted.
    private var wanted = false
    private var configObserver: NSObjectProtocol?

    private func installTapAndRun() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        voiceLog("mic format \(format.sampleRate) Hz, \(format.channelCount) ch")
        guard format.sampleRate > 0, let converter = AVAudioConverter(from: format, to: micFormat) else {
            throw AppError("The microphone isn't available right now.")
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
        wanted = true
        voiceLog("engine.start returned, running=\(engine.isRunning)")
    }

    /// How far voice processing lowers other audio (the music) from now on. No effect without voice processing.
    func setOtherAudioDucking(_ level: AVAudioVoiceProcessingOtherAudioDuckingConfiguration.Level) {
        guard echoCancelled else { return }
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: level)
    }

    var isRunning: Bool { engine.isRunning }

    func stop() {
        wanted = false
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        stopSpeaking()
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if echoCancelled { try? engine.inputNode.setVoiceProcessingEnabled(false) }
    }

    // MARK: Capture

    /// Live transcription of the turn being captured.
    let live = LiveTranscriber()

    /// Starts keeping mic audio for a turn, optionally starting with the last `preroll` seconds heard.
    func beginCapture(preroll seconds: TimeInterval = 0) {
        let start = lock.withLock { () -> [Float] in
            let count = min(preroll.count, Int(seconds * micFormat.sampleRate))
            samples = count > 0 ? Array(preroll.suffix(count)) : []
            capturing = true
            return samples
        }
        live.append(start)
    }

    /// Stops capturing and returns the turn's audio.
    func endCapture() -> [Float] {
        lock.withLock {
            capturing = false
            defer { samples.removeAll() }
            return samples
        }
    }

    /// Drops what's been captured so far but keeps capturing.
    func resetCapture() {
        lock.withLock { samples.removeAll() }
    }

    /// Muted: mic audio is dropped as it arrives. Nothing is captured, transcribed, metered, or
    /// measured; the engine keeps running so the selector can still speak.
    var muted: Bool {
        get { lock.withLock { isMuted } }
        set { lock.withLock { isMuted = newValue } }
    }
    private var isMuted = false

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        if lock.withLock({ isMuted }) { return }
        let ratio = micFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: capacity) else { return }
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
        let sink = lock.withLock { () -> (@Sendable ([Float]) -> Void)? in
            if capturing {
                samples.append(contentsOf: chunk)
                live.append(chunk)
            }
            preroll.append(contentsOf: chunk)
            if preroll.count > Self.prerollLimit { preroll.removeFirst(preroll.count - Self.prerollLimit) }
            return sampleSink
        }
        sink?(chunk)
        micSpectrum.add(chunk, sampleRate: micFormat.sampleRate)
        onLevel?(rms)
    }

    // MARK: Speaking

    /// Plays streamed speech (24 kHz mono) through the engine as it arrives, so echo cancellation
    /// hears it and the user can talk over it. `prebuffer` holds back that much audio first so a
    /// network stream doesn't stutter. `produce` feeds audio to the callback it's given, which
    /// returns false once playback was stopped. Returns false if nothing came out (so the caller
    /// can show the reply instead); a failure after audio started just ends the line there.
    func speakStream(prebuffer: TimeInterval,
                     _ produce: @escaping @Sendable (@escaping @Sendable ([Float]) -> Bool) async throws -> Void) async -> Bool {
        guard engine.isRunning else { return false }
        let gate = PlaybackGate()
        let frames = Int(prebuffer * speakerFormat.sampleRate)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let job = SpeechJob(continuation)
            // Run dry mid-line (the stream fell behind): pause cleanly and wait for a cushion
            // again, rather than letting words drop out as audio trickles in.
            let cushion = Int(0.45 * speakerFormat.sampleRate)
            job.onStarved = { [weak self] in
                // Off the audio callback: pausing the player from inside its own callback can deadlock.
                DispatchQueue.main.async {
                    guard let self, !job.isFinished else { return }
                    self.player.pause()
                    gate.rebuffer(frames: cushion)
                    voiceLog("speech ran dry mid-line; pausing to rebuffer")
                }
            }
            lock.withLock { speech = job }
            Task.detached { [weak self] in
                gate.setTarget(frames: frames)
                try? await produce { [weak self] samples in
                    guard let self, !job.isFinished else { return false }
                    self.schedule(samples, job: job, gate: gate)
                    return true
                }
                if gate.takeStart(force: true) { self?.player.play() }
                job.synthesisEnded()
            }
        }
        lock.withLock { speech = nil }
        return gate.produced
    }

    /// Playback speed for what's spoken next (1 is as generated).
    func setSpeed(_ speed: Float) {
        let rate = min(max(speed, 0.5), 1.5)
        stretch.rate = rate
        // At normal speed, skip the time-stretch entirely: it can smear or skip as it starts up.
        stretch.bypass = abs(rate - 1) < 0.01
    }

    /// Plays audio that's already rendered (24 kHz mono), returning when it's done or stopped.
    func play(_ samples: [Float]) async {
        guard !samples.isEmpty, engine.isRunning else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let job = SpeechJob(continuation)
            lock.withLock { speech = job }
            let gate = PlaybackGate()
            gate.setTarget(frames: 0)
            schedule(samples, job: job, gate: gate)
            job.synthesisEnded()
        }
        lock.withLock { speech = nil }
    }

    /// Plays a short sound straight away without waiting for it (at normal speed).
    func playSound(_ samples: [Float]) {
        guard engine.isRunning, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: speakerFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        setSpeed(1)
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// A soft two-note blip that says "heard you", played straight away.
    func chime() {
        guard engine.isRunning else { return }
        let rate = speakerFormat.sampleRate
        var samples: [Float] = []
        for (frequency, seconds) in [(880.0, 0.07), (1318.5, 0.11)] {
            let count = Int(rate * seconds)
            for i in 0..<count {
                let t = Double(i) / rate
                let envelope = min(1, Double(i) / (rate * 0.008)) * pow(1 - Double(i) / Double(count), 2)
                samples.append(Float(sin(2 * .pi * frequency * t) * envelope * 0.18))
            }
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: speakerFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func schedule(_ samples: [Float], job: SpeechJob, gate: PlaybackGate) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: speakerFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData?[0].update(from: source.baseAddress!, count: samples.count)
        }
        job.scheduled()
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in job.played() }
        if gate.add(frames: samples.count) { player.play() }
    }

    func stopSpeaking() {
        let job = lock.withLock { speech }
        player.stop()
        job?.finish()
    }
}

/// Holds back the start of neural playback until enough audio is queued to play straight through.
private final class PlaybackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var target: Int?
    private var queued = 0
    private var started = false

    /// True once any audio was generated.
    var produced: Bool { lock.withLock { queued > 0 } }

    func setTarget(frames: Int) { lock.withLock { target = frames } }

    /// Counts queued audio; true the moment playback should start.
    func add(frames: Int) -> Bool {
        lock.withLock {
            queued += frames
            guard !started, let target, queued >= target else { return false }
            started = true
            return true
        }
    }

    /// Playback ran dry: hold off again until this much more audio is queued.
    func rebuffer(frames: Int) {
        lock.withLock {
            started = false
            target = queued + frames
        }
    }

    /// True if playback hasn't started yet and there's something to play (generation is over).
    func takeStart(force: Bool) -> Bool {
        lock.withLock {
            guard !started, queued > 0 else { return false }
            started = true
            return true
        }
    }
}

/// Tracks one utterance: done once synthesis has ended and every buffer has played (or it was stopped).
private final class SpeechJob: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var pending = 0
    private var ended = false

    /// Called (from the audio thread) when everything queued has played but more is coming.
    var onStarved: (@Sendable () -> Void)?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    var isFinished: Bool { lock.withLock { continuation == nil } }

    func scheduled() { lock.withLock { pending += 1 } }

    func played() {
        let (done, starved) = lock.withLock { () -> (Bool, Bool) in
            pending -= 1
            return (ended && pending <= 0, !ended && pending <= 0)
        }
        // Everything queued has played but more is still coming.
        if starved { onStarved?() }
        if done { finish() }
    }

    func synthesisEnded() {
        let done = lock.withLock { () -> Bool in
            ended = true
            return pending <= 0
        }
        if done { finish() }
    }

    func finish() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }
}
