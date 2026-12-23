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

/// What the selector says the instant it hears you've finished, before it knows the words:
/// short lines from behind the decks. Cycled so the same one doesn't come round too soon.
enum Affirmation {
    static let lines = [
        "Got it.", "I'm on it.", "Say less.", "Heard.", "Copy that.", "Bet.", "Loud and clear.",
        "Leave it with me.", "On it.", "Okay, digging.", "Into the crates.", "Pulling it up.",
        "Cueing it up.", "One sec.", "Hold tight.", "Gotcha.", "Selector's on it.", "Coming up.",
        "Let me dig.", "Right, right.", "Nice one.", "Lining it up.",
    ]

    private static var bag: [String] = []
    private static var last = ""

    /// The next line: every line once, in shuffled order, then reshuffle (never the same twice in a row).
    @MainActor
    static func next() -> String {
        if bag.isEmpty {
            bag = lines.shuffled()
            if bag.last == last { bag.swapAt(0, bag.count - 1) }
        }
        last = bag.removeLast()
        return last
    }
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
    /// Why the selector's voice couldn't speak the last line, if it couldn't (the reply shows instead).
    private(set) var voiceProblem: String?
    /// True once the session is over on its own (a turn handed off, or nobody spoke for a while),
    /// so the voice screen should close.
    private(set) var isOver = false

    /// Gets the reply to what was heard. `sayNow` speaks the selector's opening read straight
    /// away, so it isn't silent while it researches.
    private let respond: (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn
    private let audio = VoiceAudio()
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
    private static let idleTimeout: TimeInterval = 45

    init(respond: @escaping (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn) {
        self.respond = respond
        audio.onLevel = { [weak self] rms in
            Task { @MainActor in self?.hear(rms) }
        }
    }

    func start() async {
        guard !running else { return }
        running = true
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw AppError("HeySelector needs the microphone for voice. Turn it on in Settings.")
            }
            // Quiet the music while we talk; it comes back when voice ends.
            musicWasPlaying = ApplicationMusicPlayer.shared.state.playbackStatus == .playing
            if musicWasPlaying { ApplicationMusicPlayer.shared.pause() }
            try configureAudio(forVoice: true)
            // Make sure this voice's acknowledgements and cues are saved.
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
            try audio.start()
            lastHeardAnything = Date()
            listen()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Ends the session. Music resumes unless a turn handed off to something else.
    func stop() {
        guard running else { return }
        running = false
        monitor?.cancel()
        interim?.cancel()
        audio.live.stop()
        audio.stop()
        try? configureAudio(forVoice: false)
        if musicWasPlaying && finished == nil {
            Task { try? await ApplicationMusicPlayer.shared.play() }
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

    private func listen(alreadyTalking: Bool = false) {
        phase = .listening
        heardSpeech = alreadyTalking
        lastSpeech = Date()
        listenStart = Date()
        audio.live.start()
        audio.beginCapture(withPreroll: alreadyTalking)
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.phase == .listening else { return }
                let now = Date()
                if self.heardSpeech {
                    // A pause of about a second, or a very long turn, ends it.
                    // A pause ends it: short if the words so far sound finished, longer if they trail off.
                    let pause = TurnEnd.pause(after: self.audio.live.text)
                    if now.timeIntervalSince(self.lastSpeech) > pause || now.timeIntervalSince(self.listenStart) > 30 {
                        // Hands the turn to its own task: this one is cancelled next.
                        self.endTurn()
                        return
                    }
                } else if now.timeIntervalSince(self.lastHeardAnything) > Self.idleTimeout {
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
        switch phase {
        case .listening:
            level = level * 0.6 + Double(min(rms * 12, 1)) * 0.4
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
        phase = .transcribing
        replyReady = false
        pendingCue = nil
        acknowledge()
        Task { [weak self] in await self?.runTurn(samples, liveText: liveText) }
    }

    private func runTurn(_ samples: [Float], liveText: String) async {
        let text = await transcribe(samples, liveText: liveText)
        guard let text, running else {
            if running { listen() }
            return
        }
        heard = text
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
            }
        }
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
            stop()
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

    /// Instant "got it", before transcription or ChatGPT. With the neural voice the line must already
    /// be rendered (generating it would defeat the point), otherwise a chime stands in.
    private func acknowledge() {
        let line = Affirmation.next()
        // Only a saved line; otherwise a chime (never a wait on the network).
        guard OpenAIVoice.shared.cached(line) != nil else {
            audio.chime()
            return
        }
        interim = Task { [weak self] in await self?.speakInterim(line, acknowledging: true) }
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

    private func speakInterim(_ text: String, acknowledging: Bool = false) async {
        guard running, !replyReady else { return }
        interimSpeaking = true
        await speak(text, acknowledging: acknowledging)
        interimSpeaking = false
        if running, phase == .speaking { phase = .thinking }
        if let next = pendingCue, running, !replyReady {
            pendingCue = nil
            await speakInterim(next.text)
        }
    }

    /// Speaks with OpenAI, the only voice. Without a key, or when it can't speak (bad key, no
    /// credit, no network), the reply stays on screen with the reason.
    private func speak(_ text: String, acknowledging: Bool = false) async {
        guard !text.isEmpty else { return }
        let openAI = OpenAIVoice.shared
        guard let key = openAI.usableKey else {
            if case .problem(let message) = openAI.status {
                voiceProblem = message
            } else {
                voiceProblem = "Add your OpenAI API key in Settings \u{2192} Voice to hear replies."
            }
            return
        }
        phase = .speaking
        // OpenAI's audio comes at normal speed; stretch it to the slider.
        audio.setSpeed(acknowledging ? SelectorVoice.acknowledgementSpeed : SelectorVoice.speechSpeed)
        if let ready = openAI.cached(text) {
            await audio.play(ready)
            voiceProblem = nil
            return
        }
        let voice = OpenAIVoice.voice
        let failure = FailureBox()
        let spoke = await audio.speakStream(prebuffer: 0.3) { onAudio in
            do {
                try await OpenAIVoice.stream(text, voice: voice, key: key, onAudio: onAudio)
            } catch {
                failure.set((error as? OpenAIError)?.message ?? "Couldn't reach OpenAI, so the reply is on screen.")
                await OpenAIVoice.shared.report(error)
                throw error
            }
        }
        voiceProblem = spoke ? nil : (failure.message ?? "OpenAI didn't return any audio.")
    }

    private func configureAudio(forVoice: Bool) throws {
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
