import AVFoundation
import MusicKit
import Observation
import SwiftUI

/// What the selector says back after a voice turn, and optionally what to do once it's said
/// (for example, open and play the crate it just made, which ends the voice session).
struct VoiceTurn {
    var say: String
    var then: (@MainActor () -> Void)?
}

/// The hands-free loop: listen, notice the user has stopped talking, transcribe on-device with
/// Whisper, get a reply, speak it, and listen again, until the user ends it.
@MainActor
@Observable
final class VoiceSession: NSObject {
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

    private let respond: (String) async -> VoiceTurn
    private let recorder = MicRecorder()
    private let synthesizer = AVSpeechSynthesizer()
    private var speechDone: CheckedContinuation<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var running = false
    private var musicWasPlaying = false
    /// Set when a turn hands off (say, to play a new crate); the view closes after speaking.
    private var finished: (@MainActor () -> Void)?
    /// True once a turn has handed off, so the voice screen should close.
    private(set) var handedOff = false

    // End-of-speech detection.
    private var listenStart = Date()
    private var noiseFloor: Float = 0
    private var floorSamples = 0
    private var heardSpeech = false
    private var lastSpeech = Date()

    init(respond: @escaping (String) async -> VoiceTurn) {
        self.respond = respond
        super.init()
        synthesizer.delegate = self
        recorder.onLevel = { [weak self] rms in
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
            phase = .preparing(nil)
            try await WhisperTranscriber.shared.prepare { [weak self] fraction in
                self?.phase = .preparing(fraction)
            }
            guard running else { return }
            try listen()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Ends the session. Music resumes unless a turn handed off to something else.
    func stop() {
        guard running else { return }
        running = false
        monitor?.cancel()
        recorder.stop()
        synthesizer.stopSpeaking(at: .immediate)
        speechDone?.resume()
        speechDone = nil
        try? configureAudio(forVoice: false)
        if musicWasPlaying && finished == nil {
            Task { try? await ApplicationMusicPlayer.shared.play() }
        }
    }

    /// Tapping the orb: cut a reply short, or finish the user's turn early.
    func interrupt() {
        switch phase {
        case .speaking: synthesizer.stopSpeaking(at: .immediate)
        case .listening where heardSpeech: Task { await endTurn() }
        default: break
        }
    }

    private func listen() throws {
        phase = .listening
        heardSpeech = false
        floorSamples = 0
        noiseFloor = 0
        listenStart = Date()
        try recorder.start()
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.phase == .listening else { return }
                let now = Date()
                if self.heardSpeech {
                    // A pause of about a second, or a very long turn, ends it.
                    if now.timeIntervalSince(self.lastSpeech) > 1.1 || now.timeIntervalSince(self.listenStart) > 30 {
                        await self.endTurn()
                        return
                    }
                } else if now.timeIntervalSince(self.listenStart) > 20 {
                    // Nothing said for a while: drop the audio so it doesn't pile up, keep listening.
                    self.recorder.reset()
                    self.listenStart = now
                }
            }
        }
    }

    private func hear(_ rms: Float) {
        guard phase == .listening else { return }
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
        }
    }

    private func endTurn() async {
        recorder.stop()
        monitor?.cancel()
        level = 0
        let audio = recorder.take()
        phase = .transcribing
        do {
            guard let text = try await WhisperTranscriber.shared.transcribe(audio), running else {
                if running { try listen() }
                return
            }
            heard = text
            reply = ""
            phase = .thinking
            let turn = await respond(text)
            guard running else { return }
            reply = turn.say
            finished = turn.then
            await speak(Self.spoken(turn.say))
            guard running else { return }
            if let then = finished {
                stop()
                then()
                handedOff = true
            } else {
                try listen()
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func speak(_ text: String) async {
        guard !text.isEmpty else { return }
        phase = .speaking
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice
        utterance.rate = 0.52
        await withCheckedContinuation { continuation in
            speechDone = continuation
            synthesizer.speak(utterance)
        }
    }

    private func configureAudio(forVoice: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if forVoice {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP])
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

    /// The best installed US English voice (premium, then enhanced, then default).
    private static let voice: AVSpeechSynthesisVoice? = {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
        return english.first { $0.quality == .premium }
            ?? english.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: "en-US")
    }()
}

extension VoiceSession: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishSpeaking() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishSpeaking() }
    }

    private func finishSpeaking() {
        speechDone?.resume()
        speechDone = nil
    }
}
