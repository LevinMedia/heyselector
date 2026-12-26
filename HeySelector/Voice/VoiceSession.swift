import AVFoundation
import MusicKit
import Observation
import SwiftUI

/// What the selector says back after a voice turn, and optionally what to do once it's said
/// (for example, open and play the crate it just made, which ends the voice session).
struct VoiceTurn {
    var say: String
    var then: (@MainActor () -> Void)?

    /// What voice says when a new crate is ready: just its name and the short description on
    /// its page. The longer commentary stays in the chat.
    static func announce(_ crate: Playlist) -> String {
        let blurb = crate.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return blurb.isEmpty ? "Here's \(crate.name)." : "Here's \(crate.name). \(blurb)"
    }
}

/// What the selector says while it works on a voice turn.
enum VoiceUpdate {
    /// Its opening read on the request. Always said.
    case opening(String)
    /// A short status update. Skipped if it's out of date by the time there's a gap to say it.
    case cue(VoiceCue)
    /// What's happening, shown on screen like the chat shows it: the step, and its latest searches, picks, or matches.
    case progress(PlaylistGenerator.StatusReport)
}

/// Quick, fixed status lines, like a co-pilot's. Fixed so the neural voice can render them ahead of time.
enum VoiceCue: String, CaseIterable {
    case lookingUp = "Looking that up."
    case recalling = "Checking our past chats."
    case pulling = "Pulling records."
    case reworking = "Reworking the crate."
    case matching = "Finding them in Apple Music."

    var text: String { rawValue }
}

/// The hands-free loop: listen, notice the user has stopped talking, transcribe on the phone,
/// get a reply, speak it, and listen again. The user can talk over a reply to cut it off.
/// Every turn goes into the same saved conversation as typing, so voice and text share memory.
@MainActor
@Observable
final class VoiceSession {
    enum Phase: Equatable {
        case preparing(Double?)
        case listening
        case transcribing
        case thinking
        case speaking
        case failed(String)
    }

    private(set) var phase: Phase = .preparing(nil)
    /// Smoothed mic level, 0...1, for the orb.
    private(set) var level: Double = 0
    /// What the user said last, and the selector's reply.
    private(set) var heard = ""
    private(set) var reply = ""
    /// The selector's progress while it works, as the chat shows it (nil when it isn't working).
    private(set) var progress: (title: String, detail: [String])?
    /// The step as an instrument label and counter ("PICKING", "12"), for hands-free mode.
    private(set) var stage: (label: String, counter: String?)?
    /// Everything the selector has done this turn, oldest first, for hands-free mode's rolling readout.
    private(set) var readout: [ReadoutLine] = []
    /// When the current turn went to the selector, for the readout's running time.
    private(set) var turnStartedAt: Date?
    /// The words so far while the user is talking (on-device, live).
    private(set) var liveWords = ""
    /// Why the selector's voice couldn't speak the last line, if it couldn't (the reply shows instead).
    private(set) var voiceProblem: String?
    /// True once the session is over on its own (a turn handed off, or nobody spoke for a while),
    /// so the voice screen should close.
    private(set) var isOver = false

    /// Gets the reply to what was heard. `sayNow` speaks the selector's opening read straight
    /// away, so it isn't silent while it researches.
    private let respond: (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn
    private let audio: VoiceAudio
    private var monitor: Task<Void, Never>?
    /// Speech while the selector works (its opening read, then cues), one after another.
    private var interim: Task<Void, Never>?
    private var interimSpeaking = false
    /// The newest cue waiting for a gap; older ones are dropped as stale.
    private var pendingCue: VoiceCue?
    /// Set once the final reply is ready, so no more interim speech starts.
    private var replyReady = false
    private var running = false
    private var musicWasPlaying = false
    /// Set when a turn hands off (say, to play a new crate).
    private var finished: (@MainActor () -> Void)?
    /// Talking over the selector cuts it off only during its reply, not while it thinks aloud.
    private var interruptible = false

    // End-of-speech detection.
    private var listenStart = Date()
    private var lastHeardAnything = Date()
    private var noiseFloor: Float = 0
    private var floorSamples = 0
    private var heardSpeech = false
    private var lastSpeech = Date()
    private var loudBuffers = 0

    /// Hang up after this long with nobody talking, like the Santa tracker's Poppa Elf.
    /// A wake turn hangs up much sooner, so the music comes back quickly after the reply.
    private let idleTimeout: TimeInterval

    // "Hey Selector" sessions: started by the wake phrase on standby's audio engine, one-shot.
    /// True when the wake phrase started this session.
    let isWake: Bool
    /// Lowers the music through voice processing instead of pausing it.
    private let ducks: Bool
    /// Runs a playback command if that's what was said; false hands the words to the selector.
    private let command: ((String) async -> Bool)?
    /// Hands the mic back to standby.
    private let onEnd: (() -> Void)?
    /// True once a wake turn turned out to be a request for the selector (not a playback command),
    /// so the screen shows it. Commands never show anything.
    private(set) var handedToSelector = false
    /// Speech seen in the live transcript, which counts as talking even when the music hides it from the level meter.
    private var lastLiveText = ""

    /// Tap-to-talk voice mode, with its own audio engine.
    init(respond: @escaping (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn) {
        self.respond = respond
        audio = VoiceAudio()
        idleTimeout = 45
        isWake = false
        ducks = false
        command = nil
        onEnd = nil
        audio.onLevel = { [weak self] rms in
            Task { @MainActor in self?.hear(rms) }
        }
    }

    /// A "Hey Selector" session on standby's already-running audio engine.
    init(respond: @escaping (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn,
         wakeAudio: VoiceAudio, ducks: Bool, command: @escaping (String) async -> Bool,
         onEnd: @escaping () -> Void) {
        self.respond = respond
        audio = wakeAudio
        idleTimeout = 8
        isWake = true
        self.ducks = ducks
        self.command = command
        self.onEnd = onEnd
        audio.onLevel = { [weak self] rms in
            Task { @MainActor in self?.hear(rms) }
        }
    }

    func start() async {
        guard !running else { return }
        running = true
        voiceLog("start (tap)")
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw AppError("HeySelector needs the microphone for voice. Turn it on in Settings.")
            }
            // Quiet the music while we talk; it comes back when voice ends.
            musicWasPlaying = ApplicationMusicPlayer.shared.state.playbackStatus == .playing
            if musicWasPlaying { ApplicationMusicPlayer.shared.pause() }
            try Self.configureAudio(forVoice: true)
            // Make sure this voice's cues are saved.
            OpenAIVoice.shared.warmLines()

            // Whisper downloads once (~145 MB). Until it's ready, Apple's on-device recognizer
            // stands in so voice works the first time.
            let whisper = Task { [weak self] in
                try await WhisperTranscriber.shared.prepare { fraction in
                    if case .preparing = self?.phase { self?.phase = .preparing(fraction) }
                }
            }
            if !WhisperTranscriber.shared.isReady {
                await AppleTranscriber.authorize()
                if !AppleTranscriber.isAvailable { try await whisper.value }
            }
            guard running else { return }
            voiceLog("recognizers: whisper=\(WhisperTranscriber.shared.isReady) apple=\(AppleTranscriber.isAvailable)")
            try audio.start()
            let route = AVAudioSession.sharedInstance().currentRoute
            voiceLog("engine running=\(audio.isRunning) echoCancelled=\(audio.echoCancelled) category=\(AVAudioSession.sharedInstance().category.rawValue) out=\(route.outputs.map(\.portType.rawValue)) in=\(route.inputs.map(\.portType.rawValue))")
            lastHeardAnything = Date()
            listen()
            // Watchdog: the engine has been seen to stop just after starting (another audio unit
            // shutting down). Bring it back if so.
            Task { [weak self] in
                for delay in [300, 700, 1500] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard let self, self.running else { return }
                    let ok = self.audio.ensureRunning()
                    voiceLog("watchdog after \(delay) ms: running=\(ok)")
                }
            }
            // A rising chime says voice mode is on. It waits a moment (the engine's first output
            // can be silent while voice processing settles) and never holds up listening; the mic
            // ignores it while it rings.
            chimeUntil = Date().addingTimeInterval(0.25 + VoiceSounds.enterDuration + 0.05)
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.running else { return }
                voiceLog("enter chime, engine running=\(self.audio.isRunning)")
                self.audio.playSound(VoiceSounds.enter)
            }
        } catch {
            voiceLog("start failed: \(error.localizedDescription)")
            phase = .failed(error.localizedDescription)
        }
    }

    /// The mic ignores its own opening chime until this time.
    private var chimeUntil = Date.distantPast
    /// Diagnostics: the loudest mic level since the last log line.
    private var loudestRecently: Float = 0
    private var levelCount = 0

    /// Starts from the wake phrase: the mic is already on, and the last few seconds (the wake
    /// phrase and whatever followed it) start the turn, so nothing said in one breath is lost.
    /// `manual` is a tap rather than the wake phrase: nothing's been said yet, so there's no
    /// earlier audio to keep and the turn waits for the user to start.
    func startFromWake(noiseFloor: Float, manual: Bool = false) {
        guard isWake, !running else { return }
        running = true
        if ducks {
            audio.setOtherAudioDucking(.max)
        } else {
            // After audio session switches the player can say "interrupted" while it's audibly
            // playing, so anything but a deliberate pause or stop counts as playing.
            let status = ApplicationMusicPlayer.shared.state.playbackStatus
            musicWasPlaying = status != .paused && status != .stopped
            if musicWasPlaying { ApplicationMusicPlayer.shared.pause() }
        }
        OpenAIVoice.shared.warmLines()
        // Calibrated from standby, since the user is already talking.
        self.noiseFloor = noiseFloor
        floorSamples = 6
        lastHeardAnything = Date()
        listen(alreadyTalking: !manual, preroll: manual ? 0 : 4)
    }

    /// Ends the session. Music resumes unless a turn handed off to something else.
    func stop(chime: Bool = true) {
        guard running else { return }
        running = false
        voiceLog("stop (\(isWake ? "wake" : "tap"))")
        monitor?.cancel()
        interim?.cancel()
        audio.live.stop()
        if isWake {
            // The engine stays on for standby; a chime that's still ringing out finishes.
            if phase == .speaking || interimSpeaking { audio.stopSpeaking() }
            if ducks {
                audio.setOtherAudioDucking(.min)
            } else if musicWasPlaying && finished == nil {
                Task { try? await ApplicationMusicPlayer.shared.play() }
            }
            // The engine is standby's: hand it back hearing, even if the request ended muted.
            muted = false
            audio.muted = false
            isOver = true
            onEnd?()
            return
        }
        // The same chime falling says voice mode is off. The mic and engine stay up until it's
        // rung out, then the music comes back.
        let audio = audio
        let resume = musicWasPlaying && finished == nil
        audio.stopSpeaking()
        let chimed = chime && audio.isRunning
        if chimed { audio.playSound(VoiceSounds.exit) }
        release = Task { @MainActor in
            if chimed { try? await Task.sleep(for: .seconds(VoiceSounds.exitDuration + 0.05)) }
            audio.stop()
            try? Self.configureAudio(forVoice: false)
            if resume { try? await ApplicationMusicPlayer.shared.play() }
        }
    }

    /// Set by `stop` while the closing chime rings out and the mic is released.
    private var release: Task<Void, Never>?

    /// Waits until the session has let go of the mic and audio session (after its closing chime).
    func released() async {
        await release?.value
    }

    /// Adds what the selector just did to the readout. Things that grow as they're written (the
    /// crate's name, its commentary) update their line in place; everything else gets a new line.
    private func absorb(_ lines: [PlaylistGenerator.StatusLine]) {
        for line in lines {
            switch line.kind {
            case .name, .note:
                if let index = readout.lastIndex(where: { $0.kind == line.kind }), readout.count - index <= 3 {
                    if readout[index].text != line.text { readout[index].text = line.text }
                    continue
                }
            case .thought:
                if readout.last(where: { $0.kind == .thought })?.text == line.text { continue }
            default:
                if readout.contains(where: { $0.kind == line.kind && $0.text == line.text }) { continue }
            }
            readout.append(ReadoutLine(kind: line.kind, text: line.text))
        }
        if readout.count > 40 { readout.removeFirst(readout.count - 40) }
    }

    /// A "pause" or "stop" command: leave the music paused when this session ends.
    func keepMusicPaused() {
        musicWasPlaying = false
    }

    /// True while the user has the mic off in hands-free mode.
    private(set) var muted = false

    /// The mic button: off drops everything the mic hears (a turn in progress is discarded);
    /// on picks up listening from a clean start.
    func toggleMute() {
        muted.toggle()
        audio.muted = muted
        audio.playSound(muted ? VoiceSounds.mute : VoiceSounds.unmute)
        level = 0
        voiceLog("microphone \(muted ? "off" : "on")")
        if phase == .listening {
            // Start the turn over either way, so half a sentence from before the switch never counts.
            heardSpeech = false
            audio.resetCapture()
            audio.live.start()
            liveWords = ""
            lastLiveText = ""
            listenStart = Date()
        }
        lastHeardAnything = Date()
    }

    /// What the LED analyzer shows: the user's voice while listening, the selector's while it
    /// speaks, and nil (the idle sweep) while it thinks.
    func spectrum() -> SpectrumAnalyzer.Snapshot? {
        switch phase {
        case .listening where muted:
            // No input: the meter sits dark rather than running its idle sweep.
            .init(levels: Array(repeating: 0, count: LEDSpectrum.columns), peaks: Array(repeating: 0, count: LEDSpectrum.columns))
        case .listening: audio.micSpectrum.snapshot()
        case .speaking: audio.outputSpectrum.snapshot()
        default: nil
        }
    }

    /// Tapping the orb: cut a reply short, or finish the user's turn early.
    func interrupt() {
        switch phase {
        case .speaking: audio.stopSpeaking()
        case .listening where heardSpeech: endTurn()
        default: break
        }
    }

    private func listen(alreadyTalking: Bool = false, preroll: TimeInterval = 0.6) {
        phase = .listening
        heardSpeech = alreadyTalking
        lastSpeech = Date()
        listenStart = Date()
        lastLiveText = ""
        liveWords = ""
        turnStartedAt = nil
        audio.live.start()
        audio.beginCapture(preroll: alreadyTalking ? preroll : 0)
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.phase == .listening else { return }
                let now = Date()
                let words = self.audio.live.text
                if words != self.liveWords { self.liveWords = words }
                if self.isWake {
                    // Over music the level meter can miss speech; new words in the transcript can't.
                    let text = self.audio.live.text
                    if text != self.lastLiveText {
                        self.lastLiveText = text
                        self.heardSpeech = true
                        self.lastSpeech = now
                        self.lastHeardAnything = now
                    }
                }
                if self.heardSpeech {
                    // A pause of about a second, or a very long turn, ends it.
                    // A pause ends it: short if the words so far sound finished, longer if they trail off.
                    let pause = TurnEnd.pause(after: self.audio.live.text)
                    if now.timeIntervalSince(self.lastSpeech) > pause || now.timeIntervalSince(self.listenStart) > 30 {
                        // Hands the turn to its own task: this one is cancelled next.
                        self.endTurn()
                        return
                    }
                } else if !self.muted, now.timeIntervalSince(self.lastHeardAnything) > self.idleTimeout {
                    // Nobody's talking: hang up and let the music come back.
                    self.stop()
                    self.isOver = true
                    return
                } else if now.timeIntervalSince(self.listenStart) > 20 {
                    // Drop silent audio so it doesn't pile up, keep listening.
                    self.audio.resetCapture()
                    self.listenStart = now
                }
            }
        }
    }

    private func hear(_ rms: Float) {
        loudestRecently = max(loudestRecently, rms)
        levelCount += 1
        if levelCount % 50 == 0 {
            voiceLog("mic \(levelCount) buffers, loudest \(String(format: "%.3f", loudestRecently)), floor \(String(format: "%.3f", noiseFloor)), phase \(phase), heardSpeech \(heardSpeech)")
            loudestRecently = 0
        }
        switch phase {
        case .listening:
            level = level * 0.6 + Double(min(rms * 12, 1)) * 0.4
            if Date() < chimeUntil { return }
            // Learn the room's noise for the first moment, then look for speech above it.
            if floorSamples < 6 {
                noiseFloor = (noiseFloor * Float(floorSamples) + rms) / Float(floorSamples + 1)
                floorSamples += 1
                return
            }
            if rms > max(0.012, noiseFloor * 2.8) {
                heardSpeech = true
                lastSpeech = Date()
                lastHeardAnything = lastSpeech
            }
        case .speaking where interruptible && audio.echoCancelled:
            // Talking over the reply: a few loud buffers in a row (the selector's own voice
            // is cancelled out) stop it and start the user's turn.
            loudBuffers = rms > max(0.04, noiseFloor * 4) ? loudBuffers + 1 : 0
            if loudBuffers >= 4 {
                loudBuffers = 0
                interruptible = false
                // They cut in, so drop any hand-off (the crate is still saved in the chat).
                finished = nil
                audio.stopSpeaking()
                listen(alreadyTalking: true)
            }
        default:
            break
        }
    }

    /// Ends the user's turn and runs the reply in a fresh task. Never run the turn inside
    /// `monitor`: cancelling it here would cancel the network request and transcription too.
    private func endTurn() {
        guard phase == .listening else { return }
        monitor?.cancel()
        level = 0
        let samples = audio.endCapture()
        let liveText = audio.live.text
        audio.live.stop()
        voiceLog("turn ended: \(samples.count) samples, live words \(liveText.split(separator: " ").count)")
        phase = .transcribing
        replyReady = false
        pendingCue = nil
        // A soft "heard you" blip. A wake turn plays it once it knows the words aren't a
        // playback command (those chime when they run).
        if !isWake { audio.chime() }
        Task { [weak self] in await self?.runTurn(samples, liveText: liveText) }
    }

    private func runTurn(_ samples: [Float], liveText: String) async {
        var text = await transcribe(samples, liveText: liveText)
        // The live transcript (Apple's, which was told how "Selector" is spelled) is a second
        // opinion for a wake turn's command check.
        var liveRest: String?
        if isWake {
            let live = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
            liveRest = live.isEmpty ? nil : (WakePhrase.stripLoosely(live) ?? live)
            voiceLog("wake turn heard: \"\(text ?? "")\" (live: \"\(live)\")")
        }
        if isWake, let said = text {
            // Drop "Hey Selector" itself. Follow-up turns don't start with it.
            text = WakePhrase.stripLoosely(said) ?? said
            if text?.isEmpty == true, let liveRest, !liveRest.isEmpty { text = liveRest }
            if text?.isEmpty == true {
                // Just the wake phrase: listen for the rest (the music pausing is the cue).
                guard running else { return }
                lastHeardAnything = Date()
                listen()
                return
            }
        }
        guard let text, running else {
            voiceLog("nothing transcribed")
            if running { listen() }
            return
        }
        voiceLog("transcribed \(text.split(separator: " ").count) words")
        if isWake, let command {
            var isCommand = await command(text)
            if !isCommand, let liveRest, liveRest != text, !liveRest.isEmpty {
                isCommand = await command(liveRest)
            }
            if isCommand {
                // A playback command: just do it, no sound or screen, and go back to standby.
                guard running else { return }
                stop()
                return
            }
            guard running else { return }
            audio.chime()
            handedToSelector = true
        }
        heard = text
        progress = nil
        stage = nil
        readout = []
        turnStartedAt = Date()
        reply = ""
        phase = .thinking
        replyReady = false
        pendingCue = nil
        let turn = await respond(text) { [weak self] update in
            switch update {
            case .opening(let opening):
                self?.sayNow(opening)
            case .cue(let cue):
                self?.cue(cue)
            case .progress(let report):
                self?.progress = (report.title, report.detail)
                self?.stage = (report.label, report.counter)
                self?.absorb(report.lines)
            }
        }
        voiceLog("reply ready (\(turn.say.count) chars)")
        progress = nil
        stage = nil
        replyReady = true
        pendingCue = nil
        await interim?.value
        interim = nil
        guard running else { return }
        reply = turn.say
        finished = turn.then
        interruptible = true
        await speak(Self.spoken(turn.say))
        // Talking over the reply already started the next turn.
        guard running, interruptible else { return }
        interruptible = false
        lastHeardAnything = Date()
        if let then = finished {
            // A hand-off stays in voice: no closing chime, and the new music starts only once the
            // mic and audio session are released (starting it while they're torn down stopped it).
            stop(chime: false)
            await released()
            then()
            isOver = true
        } else {
            listen()
        }
    }

    /// Whisper once it's downloaded, Apple's on-device recognizer until then.
    /// Until then the live transcript is already the answer, so there's no second pass.
    private func transcribe(_ samples: [Float], liveText: String) async -> String? {
        guard samples.count > 4_000 else { return nil }
        if WhisperTranscriber.shared.isReady {
            return try? await WhisperTranscriber.shared.transcribe(samples)
        }
        let live = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !live.isEmpty { return live }
        return await AppleTranscriber.transcribe(samples)
    }

    /// The selector's opening read, said while it gets to work (after anything already being said).
    private func sayNow(_ text: String) {
        guard running, !replyReady else { return }
        reply = text
        let previous = interim
        interim = Task { [weak self] in
            await previous?.value
            await self?.speakInterim(Self.spoken(text))
        }
    }

    /// A status cue: said now if nothing else is, otherwise kept (newest wins) for the next gap.
    private func cue(_ cue: VoiceCue) {
        guard running, !replyReady else { return }
        if interimSpeaking {
            pendingCue = cue
            return
        }
        let previous = interim
        interim = Task { [weak self] in
            await previous?.value
            await self?.speakInterim(cue.text)
        }
    }

    private func speakInterim(_ text: String) async {
        guard running, !replyReady else { return }
        interimSpeaking = true
        await speak(text)
        interimSpeaking = false
        if running, phase == .speaking { phase = .thinking }
        if let next = pendingCue, running, !replyReady {
            pendingCue = nil
            await speakInterim(next.text)
        }
    }

    /// Speaks with OpenAI, the only voice. Without a key, or when it can't speak (bad key, no
    /// credit, no network), the reply stays on screen with the reason.
    private func speak(_ text: String) async {
        guard !text.isEmpty else { return }
        let openAI = OpenAIVoice.shared
        guard let key = openAI.usableKey else {
            voiceLog("no usable OpenAI key, status \(openAI.status)")
            if case .problem(let message) = openAI.status {
                voiceProblem = message
            } else {
                voiceProblem = "Add your OpenAI API key in Settings \u{2192} Voice to hear replies."
            }
            return
        }
        phase = .speaking
        // OpenAI's audio comes at normal speed; stretch it to the slider.
        audio.setSpeed(SelectorVoice.speechSpeed)
        if let ready = openAI.cached(text) {
            await audio.play(ready)
            voiceProblem = nil
            return
        }
        let voice = OpenAIVoice.voice
        let failure = FailureBox()
        // OpenAI's stream arrives in uneven bursts at first; holding back three quarters of a
        // second lets the opening play straight through instead of catching up and stalling.
        let spoke = await audio.speakStream(prebuffer: 0.75) { onAudio in
            do {
                try await OpenAIVoice.stream(text, voice: voice, key: key, onAudio: onAudio)
            } catch {
                failure.set((error as? OpenAIError)?.message ?? "Couldn't reach OpenAI, so the reply is on screen.")
                await OpenAIVoice.shared.report(error)
                throw error
            }
        }
        voiceProblem = spoke ? nil : (failure.message ?? "OpenAI didn't return any audio.")
        voiceLog("spoke=\(spoke) problem=\(voiceProblem ?? "none")")
    }

    private static func configureAudio(forVoice: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if forVoice {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        } else {
            try session.setCategory(.playback, mode: .default)
        }
        try session.setActive(true)
    }

    /// Spoken replies stay short: the first few sentences, read like a friend would say them.
    private static func spoken(_ text: String) -> String {
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, stop in
            if let sentence { sentences.append(sentence.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if sentences.count == 3 { stop = true }
        }
        return sentences.joined(separator: " ")
    }
}

/// Carries an error message out of a background speech task.
private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var message: String? { lock.withLock { stored } }
    func set(_ message: String) { lock.withLock { if stored == nil { stored = message } } }
}

/// One line in hands-free mode's readout. Its identity stays put when its text grows.
struct ReadoutLine: Identifiable, Equatable {
    let id = UUID()
    let kind: PlaylistGenerator.StatusLine.Kind
    var text: String
}
