import AVFoundation
import Foundation
import MusicKit
import Observation
import Speech
import SwiftUI

// "Hey Selector": while music plays, the mic listens on the phone for the wake phrase. A
// playback command ("next", "play Gold Digger") runs straight away with a chime; anything else
// goes to the selector as a normal voice turn. Recognition is Apple's, on-device only, and only
// the words are looked at, never kept.

/// Finds and strips the wake phrase in recognized text.
enum WakePhrase {
    /// "hey selector", loosely: how the recognizer tends to spell it, and the sound-system "selecta".
    /// Only "hey"/"hay": "a selecta" turns up in the very dancehall and sound-system lyrics these
    /// crates are full of ("I'm a selecta"). Looser spellings are for `stripLoosely`, once woken.
    private static let pattern = #"\b(?:hey|hay)\W+(?:selector|selecta|selecter|selectah)\b"#

    /// Words to bias the recognizer towards.
    static let contextualStrings = ["Hey Selector", "Selector", "Selecta"]

    /// True when the text contains the wake phrase.
    static func matches(_ text: String) -> Bool {
        range(in: text) != nil
    }

    /// What was said after the first wake phrase, trimmed, or nil if there's no wake phrase.
    /// "Hey Selector, play Gold Digger." → "play Gold Digger."
    static func strip(_ text: String) -> String? {
        guard let range = range(in: text) else { return nil }
        let rest = text[range.upperBound...]
        return rest.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }

    /// Once woken, how a second transcription (Whisper, which gets no spelling hints) might write
    /// the wake phrase: "Hey, select a", "Selectors", "Hey selecta's"… Only for stripping, never for waking.
    private static let loosePattern =
        #"\b(?:(?:hey|hay|hi|a|ok|okay)\W+)?(?:selector|selecta|selecter|selectah|selectors|selector's|select a|select her)\b"#

    /// What was said after the wake phrase, written however a transcriber spelled it, or nil if it's not there.
    static func stripLoosely(_ text: String) -> String? {
        if let strict = strip(text) { return strict }
        guard let range = text.range(of: loosePattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return text[range.upperBound...].trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static func range(in text: String) -> Range<String.Index>? {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive])
    }
}

/// Playback commands that run without the selector: no network call and no model, so they're instant.
enum PlaybackCommand: Equatable {
    case next
    case previous
    case restart
    /// Carry on playing what's paused.
    case resume
    /// Pause (stop keeps the place too, so "play" carries on from there).
    case pause
    case play(PlaylistEntry)

    /// Parses what was said after the wake phrase against the crate that's playing.
    /// Returns nil for anything else, which then goes to the selector.
    @MainActor
    static func parse(_ text: String, crate: Playlist?) -> PlaybackCommand? {
        parse(text, entries: crate?.orderedEntries ?? [])
    }

    /// The same, against a list of entries (only ones matched in Apple Music can be played).
    static func parse(_ text: String, entries: [PlaylistEntry]) -> PlaybackCommand? {
        let words = words(text)
        guard !words.isEmpty else { return nil }
        let phrase = words.joined(separator: " ")
        if nextPhrases.contains(phrase) { return .next }
        if previousPhrases.contains(phrase) { return .previous }
        if restartPhrases.contains(phrase) { return .restart }
        if resumePhrases.contains(phrase) { return .resume }
        if pausePhrases.contains(phrase) { return .pause }

        // "play X", "put on X", "play X by Y"
        for verb in ["play", "put on", "drop", "spin"] where phrase.hasPrefix(verb + " ") {
            let wanted = String(phrase.dropFirst(verb.count + 1))
            if let entry = song(wanted, in: entries) { return .play(entry) }
        }
        return nil
    }

    /// True while what's been said so far could still turn into a command ("", "go", "skip this",
    /// "play gold"), so the fast path should wait for more words rather than hand off to the selector.
    static func mightBecome(_ text: String) -> Bool {
        let phrase = words(text).joined(separator: " ")
        guard !phrase.isEmpty else { return true }
        let all = nextPhrases.union(previousPhrases).union(restartPhrases).union(resumePhrases).union(pausePhrases)
        if all.contains(where: { $0 == phrase || $0.hasPrefix(phrase + " ") || $0.hasPrefix(phrase) && !phrase.contains(" ") }) {
            return true
        }
        return ["play", "put on", "put", "drop", "spin"].contains { phrase == $0 || phrase.hasPrefix($0 + " ") }
    }

    /// Next, previous or restart: transport commands, safe to run the moment they're heard.
    /// (Resume isn't: "play…" might be the start of a song title.)
    var isTransport: Bool {
        switch self {
        case .next, .previous, .restart, .pause: true
        case .resume, .play: false
        }
    }

    /// The entry whose title (or "title by artist") is exactly what was asked for.
    /// The entry asked for, by title ("play Gold Digger"), "title by artist", or artist ("play the
    /// DJ Quik song", "play something by Nas"), allowing for how speech recognition spells names
    /// ("DJ quick") and runs words together ("OnA"). Nil when nothing in the crate is close.
    private static func song(_ wanted: String, in entries: [PlaylistEntry]) -> PlaylistEntry? {
        var asked = MusicService.normalize(wanted)
        // "the DJ Quik song", "something by Nas", "a Nas track": the name inside.
        for lead in ["something by ", "a song by ", "anything by ", "some ", "a ", "the "] where asked.hasPrefix(lead) {
            asked = String(asked.dropFirst(lead.count))
        }
        for tail in [" song", " track", " tune", " one", " record", " joint"] where asked.hasSuffix(tail) {
            asked = String(asked.dropLast(tail.count))
        }
        let wanted = loose(asked)
        guard !wanted.isEmpty else { return nil }
        let playable = entries.filter { $0.appleMusicID != nil }
        func title(_ entry: PlaylistEntry) -> String { loose(MusicService.normalize(entry.matchedTitle ?? entry.title)) }
        func artist(_ entry: PlaylistEntry) -> String { loose(MusicService.normalize(entry.matchedArtist ?? entry.artist)) }

        // "Gold Digger by Kanye" for "Kanye West"; a bare "…by" (cut off) isn't an artist yet.
        func titleByPartialArtist(_ entry: PlaylistEntry) -> Bool {
            let rest = String(wanted.dropFirst(title(entry).count + 2))
            return wanted.hasPrefix(title(entry) + "by") && !rest.isEmpty && artist(entry).hasPrefix(rest)
        }
        // A title that ends in "by" ("Passin' Me By", "Stand By") is still an exact match.
        if let exact = playable.first(where: { title($0) == wanted }) { return exact }
        // Otherwise "…by" with nothing after it: the artist is still being said.
        if asked == "by" || asked.hasSuffix(" by") { return nil }
        if let both = playable.first(where: { wanted == title($0) + "by" + artist($0)
            || titleByPartialArtist($0) }) {
            return both
        }
        if let byArtist = playable.first(where: { artist($0) == wanted }) { return byArtist }
        // Close enough: a misheard letter or two in a title or an artist.
        let scored = playable.flatMap { entry in
            [(entry, similarity(title(entry), wanted)), (entry, similarity(artist(entry), wanted))]
        }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 0.8 else { return nil }
        return best.0
    }

    /// For comparing names as they sound: no spaces, and "ck" heard the same as "k".
    private static func loose(_ normalized: String) -> String {
        normalized.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "ck", with: "k")
    }

    /// 1 for the same string, falling towards 0 as more letters differ (edit distance).
    static func similarity(_ a: String, _ b: String) -> Double {
        let (x, y) = (Array(a), Array(b))
        guard !x.isEmpty, !y.isEmpty else { return x.isEmpty && y.isEmpty ? 1 : 0 }
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var current = [i] + Array(repeating: 0, count: y.count)
            for j in 1...y.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return 1 - Double(previous[y.count]) / Double(max(x.count, y.count))
    }

    /// Lowercased words without punctuation or polite filler ("can you", "please").
    private static func words(_ text: String) -> [String] {
        var words = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "&" })
            .map(String.init)
        let leading: [[String]] = [["can", "you"], ["could", "you"], ["will", "you"], ["please"], ["just"], ["yo"], ["ok"], ["okay"]]
        var changed = true
        while changed {
            changed = false
            for filler in leading where words.starts(with: filler) {
                words.removeFirst(filler.count)
                changed = true
            }
        }
        if words.last == "please" { words.removeLast() }
        return words
    }

    private static let nextPhrases: Set<String> = [
        "next", "next one", "next song", "next track", "next tune", "skip", "skip it", "skip this",
        "skip this one", "skip this song", "skip this track", "skip song", "skip track", "skip the song",
        "skip the track", "play the next one", "play the next song", "go next", "go to the next one",
        "go to the next song", "play the next track", "next tune please", "skip ahead",
    ]
    private static let previousPhrases: Set<String> = [
        "previous", "previous one", "previous song", "previous track", "go back", "back", "back one",
        "last song", "last one", "last track", "play the last one", "play the last song",
        "play the previous one", "play the previous song", "go to the previous song", "go back one",
        "previous track please", "back a track", "last tune",
    ]
    private static let resumePhrases: Set<String> = [
        "play", "play it", "play the music", "play music", "play the song", "play the track", "resume",
        "resume the music", "resume playing", "keep playing", "keep going", "unpause", "carry on",
        "start the music", "start playing", "music on", "back on", "go on",
    ]
    private static let pausePhrases: Set<String> = [
        "pause", "pause it", "pause this", "pause the music", "pause music", "pause the song", "stop",
        "stop it", "stop this", "stop the music", "stop music", "stop playing", "stop the song", "hold it",
        "hold up", "hold on", "kill it", "kill the music", "cut it", "cut the music",
    ]
    private static let restartPhrases: Set<String> = [
        "restart", "restart it", "restart this", "restart the song", "restart the track", "restart this song",
        "from the top", "take it from the top", "start over", "start it over", "start it again",
        "play it again", "again", "rewind", "rewind it", "run it back", "pull up", "pull it up",
        "start this track over", "start the track over", "start this song over", "start the song over",
        "start this over", "start it from the beginning", "from the beginning", "restart the tune",
    ]
}

/// Listens for the wake phrase in standby audio with Apple's on-device recognizer. The request
/// restarts every so often (long ones drift and slow down) and after every match.
final class WakeListener: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var restartTimer: Timer?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    /// Called on the main actor with the whole partial transcript each time it changes, once it
    /// contains the wake phrase (so the words after it can be read as they arrive).
    var onWake: (@MainActor (String) -> Void)?

    private static let requestLifetime: TimeInterval = 50

    @MainActor
    func start() {
        stop()
        guard AppleTranscriber.isAvailable, let recognizer = AppleTranscriber.recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        request.contextualStrings = WakePhrase.contextualStrings
        let generation = lock.withLock { () -> Int in
            self.generation += 1
            self.request = request
            return self.generation
        }
        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self, self.lock.withLock({ self.generation == generation }) else { return }
            if let result, WakePhrase.matches(result.bestTranscription.formattedString) {
                let text = result.bestTranscription.formattedString
                Task { @MainActor in
                    guard self.lock.withLock({ self.generation == generation }) else { return }
                    self.onWake?(text)
                }
            } else if error != nil || result?.isFinal == true {
                // The recognizer ended the request on its own: start a fresh one.
                Task { @MainActor in
                    // A short wait so a recognizer that keeps failing doesn't spin.
                    try? await Task.sleep(for: .milliseconds(500))
                    guard self.lock.withLock({ self.generation == generation }) else { return }
                    self.start()
                }
            }
        }
        lock.withLock { if self.generation == generation { self.task = task } }
        restartTimer = Timer.scheduledTimer(withTimeInterval: Self.requestLifetime, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.start() }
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

    @MainActor
    func stop() {
        restartTimer?.invalidate()
        restartTimer = nil
        let (request, task) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            generation += 1
            defer { self.request = nil; self.task = nil }
            return (self.request, self.task)
        }
        request?.endAudio()
        task?.cancel()
    }
}

/// Runs "Hey Selector" standby: the mic and wake listener are on only while the setting is on,
/// music is playing, the app is on screen, and tap-to-talk voice mode isn't open. On the wake
/// phrase it starts a one-shot voice session on the same audio engine (two engines fight over the mic).
@MainActor
@Observable
final class WakeWordController {
    static let enabledKey = "heySelectorEnabled"
    /// Device-test settings (Debug builds show them in Voice settings).
    static let voiceProcessingKey = "heySelectorVoiceProcessing"
    static let duckKey = "heySelectorDucks"

    /// The voice session started by the wake phrase, while it runs. The home screen shows it.
    private(set) var session: VoiceSession?
    /// True while standby is listening for the wake phrase.
    private(set) var isListening = false
    /// Why standby couldn't start, for Settings.
    private(set) var problem: String?

    /// The selector's reply to a wake turn that isn't a playback command. Set by the home screen.
    @ObservationIgnored var respond: ((String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn)?

    @ObservationIgnored private let music: MusicService
    @ObservationIgnored private var audio: VoiceAudio?
    @ObservationIgnored private let listener = WakeListener()
    @ObservationIgnored private var sceneActive = false
    @ObservationIgnored private var tapVoiceOpen = 0
    /// The room's level while standing by, so a wake turn's end-of-speech detection starts calibrated.
    @ObservationIgnored private let ambient = AmbientLevel()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// When something interrupted the audio session (a call, Siri, or the music player starting up),
    /// until it's over or the music is clearly playing again.
    @ObservationIgnored private var interruptedAt: Date?
    /// Music counts as playing until then: a wake turn just ended and the music is coming back,
    /// so standby isn't torn down and rebuilt in between.
    @ObservationIgnored private var resumeGrace = Date.distantPast

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// True after voice mode handed off to a crate: voice stays live through "Hey Selector" from then
    /// on, even with the setting off. Only the composer's X ends it; nothing else (pausing, song
    /// changes, interruptions, the app leaving the screen) does.
    private(set) var voiceLive = false
    /// Shows the now-playing view (one song at a time, artwork and the beat aura).
    var showsNowPlaying = false

    /// Tap-to-talk voice mode to show: where it was opened from, and how that screen answers.
    struct VoiceRequest {
        var context: String
        var respond: (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn
        var onKeyboard: () -> Void
    }
    /// Voice mode, when it's open. Home presents it and the now-playing view in one full-screen
    /// cover, so a hand-off swaps one for the other in place, with nothing flashing in between.
    var voiceRequest: VoiceRequest?
    var showsVoiceCover: Bool { voiceRequest != nil }
    /// Hands-free mode fading itself out before it goes (a hand-off): it watches this.
    private(set) var voiceDipping = false
    /// Bumped when hands-free mode has gone, so the screen underneath fades back up.
    private(set) var revealTick = 0

    /// Opens hands-free mode. No slide: it fades itself up from black (a dip), like it leaves.
    func openVoice(_ request: VoiceRequest) {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { voiceRequest = request }
    }

    /// Hands-free mode closed: back to the single view if that's where it was opened from,
    /// otherwise the cover goes away.
    func closeVoiceMode() {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { voiceRequest = nil }
        voiceDipping = false
        revealTick += 1
    }

    /// The full-screen cover went away some other way.
    func voiceCoverClosed() {
        voiceRequest = nil
        voiceDipping = false
    }
    /// The music's pulse as the mic hears it, 0...1, for the auras. Zero when standby isn't listening.
    private(set) var beat: Double = 0
    @ObservationIgnored private let beatFollower = BeatFollower()

    /// For the composer's aura: listening for "Hey Selector", or in a wake turn.
    var isActive: Bool { isListening || session != nil }

    /// Voice mode just handed off (say, to play a new crate): keep listening for "Hey Selector".
    func carryOverFromVoice() {
        voiceLive = true
        // Swaps voice mode for the now-playing view in place (or opens it, after a wake turn).
        showsNowPlaying = true
        // Hands-free mode dips out (fades to black), then the crate's song view fades up.
        if voiceRequest != nil {
            voiceDipping = true
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(320))
                self?.closeVoiceMode()
            }
        }
        // The new crate should be playing. If starting it got lost in the audio handover, start it.
        Task { [weak self] in
            for delay in [3.0, 6.0] {
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.voiceLive, self.session == nil, !self.music.isPlaying else { continue }
                voiceLog("hand-off: crate isn't playing after \(Int(delay)) s; starting it")
                try? await ApplicationMusicPlayer.shared.play()
            }
        }
        // The crate takes a moment to start playing.
        // A plain set, not `max`: voice is live from here, where the grace means "don't start before",
        // so a leftover setting-only voice-pause hold mustn't hold back standby.
        resumeGrace = Date().addingTimeInterval(6)
        update()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6.2))
            self?.update()
        }
    }
    private var usesVoiceProcessing: Bool {
        UserDefaults.standard.object(forKey: Self.voiceProcessingKey) as? Bool ?? true
    }
    private var prefersDucking: Bool { UserDefaults.standard.bool(forKey: Self.duckKey) }

    /// Outputs the echo canceller can't pair with the built-in mic. On these, voice processing makes
    /// iOS move everything (the music too) to the phone's speaker, so standby runs without it.
    /// No AirPlay: standby's category doesn't allow it (no `.allowAirPlay`), so it never shows up
    /// here, and standby pulls AirPlay playback back onto the phone regardless.
    nonisolated private static let externalOutputs: Set<AVAudioSession.Port> =
        [.bluetoothA2DP, .carAudio, .bluetoothLE]

    /// Whether standby uses voice processing on this route: the setting, unless the audio is going
    /// to a Bluetooth or car output.
    nonisolated static func standbyUsesVoiceProcessing(outputs: [AVAudioSession.Port], setting: Bool) -> Bool {
        setting && !outputs.contains(where: externalOutputs.contains)
    }

    /// Whether running standby (voice processing `running`) needs rebuilding for this route.
    /// Rebuilding switches the category and interrupts the music, so only when the choice changes.
    nonisolated static func standbyNeedsRebuild(outputs: [AVAudioSession.Port], setting: Bool, running: Bool) -> Bool {
        standbyUsesVoiceProcessing(outputs: outputs, setting: setting) != running
    }

    init(music: MusicService) {
        self.music = music
        listener.onWake = { [weak self] text in self?.heardWake(text) }
        watchMusic()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began
            let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self else { return }
                voiceLog("audio session interruption \(began ? "began" : "ended"), reason \(reason.map(String.init) ?? "none")")
                if began { self.interruptionBegan() } else { self.interruptedAt = nil; self.update() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                // Only devices coming and going. Standby's own category switch reports
                // `.categoryChange` and `.override`; reacting to those would loop.
                guard let self, reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                self.routeChanged(reason == .newDeviceAvailable ? "device connected" : "device disconnected")
            }
        })
    }

    @ObservationIgnored private var routeRebuild: Task<Void, Never>?
    /// A device came or went during a wake turn, which has the engine: check the route once it ends.
    @ObservationIgnored private var routeChangedDuringSession = false

    /// A device connected or disconnected (say, the car's Bluetooth) while standing by: rebuild
    /// standby if the new route needs a different voice-processing choice. Debounced, since a
    /// connection can report several changes in a row, and checked once the route has settled.
    private func routeChanged(_ reason: String) {
        voiceLog("audio route changed: \(reason), out=\(Self.describeOutputs())")
        routeRebuild?.cancel()
        routeRebuild = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.isListening, let audio = self.audio else { return }
            guard self.session == nil else {
                self.routeChangedDuringSession = true
                return
            }
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
            guard Self.standbyNeedsRebuild(outputs: outputs, setting: self.usesVoiceProcessing,
                                           running: audio.voiceProcessing) else {
                voiceLog("route change: standby keeps voice processing \(audio.voiceProcessing ? "on" : "off")")
                return
            }
            self.stopStandby("route changed (\(reason))")
            self.update()
        }
    }

    private static func describeOutputs() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portType.rawValue) \($0.portName)" }.joined(separator: ", ")
    }

    /// Asks for the microphone and speech recognition when the setting is turned on.
    func enable(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        problem = nil
        if on {
            guard await AVAudioApplication.requestRecordPermission() else {
                problem = "Hey Selector needs the microphone. Turn it on in Settings."
                return
            }
            await AppleTranscriber.authorize()
            guard AppleTranscriber.isAvailable else {
                problem = "Hey Selector needs on-device speech recognition. Turn on Speech Recognition for HeySelector in Settings."
                return
            }
        }
        update()
    }

    func setSceneActive(_ active: Bool) {
        sceneActive = active
        if !active {
            // Voice stays live; the mic just pauses until the app is back on screen.
            endSession()
        }
        update()
    }

    /// Tap-to-talk voice mode is opening: it owns the mic until it closes.
    func tapVoiceOpened() {
        voiceLog("tap voice opened; standby was \(isListening ? "listening" : "off")")
        tapVoiceOpen += 1
        endSession()
        update()
    }

    func tapVoiceClosed() {
        tapVoiceOpen = max(0, tapVoiceOpen - 1)
        update()
    }

    /// The composer's X: leave voice. The closing chime plays on standby's engine, then the mic goes off
    /// (unless the Hey Selector setting keeps it on).
    func endVoiceLive() {
        guard voiceLive else { return }
        voiceLog("voice live ended: X tapped")
        voiceLive = false
        // Voice off leaves you where you are: the single view and the list are a viewing choice.
        session?.stop()
        if let audio, audio.isRunning, !isEnabled {
            audio.playSound(VoiceSounds.exit)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(VoiceSounds.exitDuration + 0.05))
                self?.update()
            }
        } else {
            update()
        }
    }

    /// Ends a wake turn early (the overlay's close button).
    func dismissSession() {
        session?.stop()
    }

    /// Starts or stops standby to match the current state.
    func update() {
        guard session == nil else { return }
        #if DEBUG
        if debugFrozen { return }
        #endif
        let permitted = AVAudioApplication.shared.recordPermission == .granted && AppleTranscriber.isAvailable
        let wanted: Bool
        let mayStart: Bool
        if voiceLive {
            // Once the music's playing, only "Hey Selector" interrupts, and only the X ends voice.
            // Pauses, song changes and the player's status don't matter. The mic only steps aside
            // for things that need it (tap voice mode, a call, the app off screen) and comes back.
            wanted = sceneActive && tapVoiceOpen == 0 && interruptedAt == nil && permitted
            // Don't switch the audio session while a new crate is starting up (it can stop it).
            mayStart = music.isPlaying || Date() >= resumeGrace
        } else {
            // The Settings toggle on its own: listen only while music plays. A stop has to last a
            // few seconds to count, so a blip (like the one switching the mic on causes) doesn't
            // tear standby down and start the cycle again.
            let playing = music.isPlaying || Date() < resumeGrace || Date().timeIntervalSince(lastPlayingAt) < 3
            wanted = isEnabled && sceneActive && tapVoiceOpen == 0 && playing && interruptedAt == nil && permitted
            mayStart = music.isPlaying
        }
        if (isEnabled || voiceLive) && !isListening && !(wanted && mayStart) {
            voiceLog("standby not starting: live \(voiceLive), scene \(sceneActive), tap voice \(tapVoiceOpen), music \(music.isPlaying), grace \(Date() < resumeGrace), interrupted \(interruptedAt != nil), permitted \(permitted)")
        }
        if wanted && !isListening && mayStart {
            startStandby()
        } else if !wanted && isListening {
            stopStandby("live \(voiceLive), scene \(sceneActive), tap voice \(tapVoiceOpen), music \(music.isPlaying), interrupted \(interruptedAt != nil)")
        }
    }

    /// A call or Siri takes the mic: stand down, and come back once it's over. But switching the
    /// audio session while the music player runs also reports an interruption, with everything
    /// carrying on. So first try to take the session straight back; only if that fails is it real.
    private func interruptionBegan() {
        let wasPlaying = music.isPlaying || Date().timeIntervalSince(lastPlayingAt) < 1.5
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self else { return }
            if self.isListening, let audio = self.audio, self.voiceLive || wasPlaying {
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    let running = audio.ensureRunning()
                    if self.session == nil { self.listener.start() }
                    voiceLog("interruption: took the audio session back, engine running=\(running)")
                    if self.session == nil { self.rescueMusic(ifItWasPlaying: wasPlaying) }
                    return
                } catch {
                    voiceLog("interruption: couldn't take the audio session back (\(error.localizedDescription))")
                }
            }
            self.interruptedAt = Date()
            self.endSession()
            if self.isListening { self.stopStandby("interrupted") }
            // Keep trying to come back while voice should be on (the "ended" notice doesn't always come).
            while self.voiceLive || self.isEnabled {
                try? await Task.sleep(for: .seconds(3))
                guard self.interruptedAt != nil else { return }
                self.interruptedAt = nil
                self.update()
                if self.isListening || !(self.voiceLive || self.isEnabled) { return }
                self.interruptedAt = Date()
            }
        }
    }

    // MARK: Standby

    private func startStandby() {
        voiceLog("standby starting")
        let musicWasPlayingAtStart = music.isPlaying
        do {
            let session = AVAudioSession.sharedInstance()
            // No HFP: it would drop car Bluetooth to call-quality mono for as long as standby runs.
            // Over Bluetooth the phone's own mic listens.
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
            // Voice processing would pull a Bluetooth or car route onto the phone's speaker.
            let outputs = session.currentRoute.outputs.map(\.portType)
            let voiceProcessing = Self.standbyUsesVoiceProcessing(outputs: outputs, setting: usesVoiceProcessing)
            voiceLog("standby route: out=[\(Self.describeOutputs())], voice processing \(voiceProcessing ? "on" : "off")")
            let audio = VoiceAudio()
            try audio.start(voiceProcessing: voiceProcessing, otherAudioDucking: .min)
            self.audio = audio
            attachListener(to: audio)
            isListening = true
            problem = nil
            watchHealth(of: audio)
            rescueMusic(ifItWasPlaying: musicWasPlayingAtStart)
        } catch {
            audio?.stop()
            audio = nil
            isListening = false
            voiceLog("standby failed to start: \(error.localizedDescription)")
            problem = error.localizedDescription
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        }
    }

    private func stopStandby(_ reason: String = "not wanted") {
        if isListening { voiceLog("standby stopping: \(reason)") }
        finishWakeDecision()
        // The next standby reads the route when it starts.
        routeChangedDuringSession = false
        beat = 0
        listener.stop()
        audio?.onSamples = nil
        audio?.onLevel = nil
        audio?.stop()
        audio = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    }

    /// Recent rebuilds, so a mic that keeps dying doesn't rebuild forever.
    @ObservationIgnored private var rebuilds: [Date] = []

    /// Every 2 s while standing by: if no mic audio arrived (seen after audio session switches
    /// while the music player runs: the engine says it's running but delivers nothing), rebuild.
    private func watchHealth(of audio: VoiceAudio) {
        Task { [weak self] in
            var last = -1
            while true {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isListening, self.audio === audio else { return }
                // A wake turn has the mic, and feeds its own meter.
                guard self.session == nil else { last = -1; continue }
                let now = self.beatFollower.buffers
                defer { last = now }
                guard last >= 0, now == last else { continue }
                self.rebuilds = self.rebuilds.filter { Date().timeIntervalSince($0) < 30 } + [Date()]
                guard self.rebuilds.count <= 3 else {
                    // Keeps dying: back off for a bit, then try again.
                    voiceLog("standby mic silent again; 3 rebuilds in 30 s, retrying in 10 s")
                    self.stopStandby("mic keeps going silent")
                    try? await Task.sleep(for: .seconds(10))
                    self.update()
                    return
                }
                voiceLog("standby mic silent for 2 s (engine running=\(audio.isRunning)); rebuilding")
                self.stopStandby("mic silent")
                self.update()
                return
            }
        }
    }

    private func attachListener(to audio: VoiceAudio) {
        let listener = listener
        let ambient = ambient
        audio.onSamples = { listener.append($0) }
        let follower = beatFollower
        audio.onLevel = { [weak self] rms in
            ambient.add(rms)
            let pulse = follower.add(rms)
            Task { @MainActor in self?.beat = pulse }
        }
        listener.start()
    }

    // MARK: Wake

    // The wake phrase's partial transcript, while deciding between the fast path and a session.
    @ObservationIgnored private var wakeHeardAt: Date?
    @ObservationIgnored private var wakeText = ""
    @ObservationIgnored private var wakeTextChangedAt = Date()

    /// The wake phrase is in the standby transcript. Simple transport commands said right after it
    /// ("next", "skip", "go back", "start this over") run straight from this transcript, with no
    /// pause, sound, or anything on screen. Anything else (or a pause after "Hey Selector") opens a
    /// wake session, which pauses the music and listens properly.
    private func heardWake(_ text: String) {
        guard session == nil, isListening else { return }
        if text != wakeText {
            wakeText = text
            wakeTextChangedAt = Date()
        }
        guard wakeHeardAt == nil else { return }
        wakeHeardAt = Date()
        voiceLog("wake phrase heard")
        Task { [weak self] in
            while let self, let heardAt = self.wakeHeardAt, self.session == nil, self.isListening {
                if self.decideWake(heardAt: heardAt) { return }
                try? await Task.sleep(for: .milliseconds(60))
            }
            // Standby went away mid-phrase without deciding: clear it, or every later wake phrase
            // would be ignored.
            self?.finishWakeDecision()
        }
    }

    /// One look at the words after the wake phrase. True once it's decided.
    private func decideWake(heardAt: Date) -> Bool {
        let rest = WakePhrase.strip(wakeText) ?? ""
        let settled = Date().timeIntervalSince(wakeTextChangedAt)
        let waited = Date().timeIntervalSince(heardAt)
        if let command = PlaybackCommand.parse(rest, crate: music.nowPlaying) {
            // Transport waits only long enough to be sure the sentence is over ("next" vs "next week's…");
            // a song name waits a little longer in case the title is still coming.
            if settled >= (command.isTransport ? 0.35 : 0.6) {
                voiceLog(String(format: "fast command after %.2fs: %@", waited, rest))
                finishWakeDecision()
                listener.start()
                Task { _ = await self.run(rest) }
                return true
            }
            return false
        }
        // The recognizer's first guess at new words is often rough and gets corrected a moment
        // later, so a non-command waits to settle unless it's clearly a longer sentence.
        let clearlyARequest = !PlaybackCommand.mightBecome(rest)
            && (settled >= 0.3 || rest.split(separator: " ").count >= 3)
        if clearlyARequest || (rest.isEmpty && waited > 0.9) || waited > 2.5 {
            voiceLog(String(format: "wake: handing to a session after %.2fs, heard after the wake phrase: \"%@\"", waited, rest))
            finishWakeDecision()
            wake()
            return true
        }
        return false
    }

    private func finishWakeDecision() {
        wakeHeardAt = nil
        wakeText = ""
    }

    #if DEBUG
    /// For the composer demo: look live without a microphone.
    func debugPretendLive() {
        debugFrozen = true
        voiceLive = true
        isListening = true
    }
    @ObservationIgnored private var debugFrozen = false
    #endif

    /// The pink button on the now-playing view: the same as saying "Hey Selector".
    func talkNow() {
        guard session == nil, isListening else { return }
        finishWakeDecision()
        wake(manual: true)
    }

    private func wake(manual: Bool = false) {
        guard session == nil, let audio, isListening else {
            if isListening, session == nil { listener.start() }
            return
        }
        listener.stop()
        audio.onSamples = nil
        beat = 0
        // Duck only if the device test showed voice processing can lower the music; otherwise pause.
        let duck = prefersDucking && audio.voiceProcessing
        let session = VoiceSession(respond: { [weak self] heard, update in
            guard let respond = self?.respond else { return VoiceTurn(say: "") }
            return await respond(heard, update)
        }, wakeAudio: audio, ducks: duck, command: { [weak self] text in
            await self?.run(text) ?? false
        }, onEnd: { [weak self] in
            self?.sessionEnded()
        })
        self.session = session
        voiceLog("wake session (not a quick command)")
        session.startFromWake(noiseFloor: ambient.floor, manual: manual)
    }

    private func sessionEnded() {
        session = nil
        guard let audio, isListening else { return update() }
        attachListener(to: audio)
        // A device came or went during the turn: check the route now standby has the engine back.
        if routeChangedDuringSession {
            routeChangedDuringSession = false
            routeChanged("during a wake turn")
        }
        // Music may have stopped (or a tap session opened) while the turn ran; check once it's had time to resume.
        // Only ever extend it: a "stop" in this session has just set the longer voice-pause hold.
        resumeGrace = max(resumeGrace, Date().addingTimeInterval(3))
        update()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            self?.update()
        }
    }

    private func endSession() {
        session?.stop()
    }

    /// Runs a playback command if that's what was said. Returns false to hand it to the selector.
    private func run(_ text: String) async -> Bool {
        guard let command = PlaybackCommand.parse(text, crate: music.nowPlaying) else { return false }
        switch command {
        case .next: await music.next()
        case .previous: await music.previous()
        case .restart: music.restart()
        case .resume: try? await ApplicationMusicPlayer.shared.play()
        case .pause:
            ApplicationMusicPlayer.shared.pause()
            // A request in progress would otherwise bring the music back when it ends.
            session?.keepMusicPaused()
            // With only the Settings toggle on, standby follows the music and would stop now, so
            // "Hey Selector, play the music" could never be heard. Keep listening for a while.
            if !voiceLive {
                resumeGrace = Date().addingTimeInterval(Self.voicePauseHold)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.voicePauseHold + 0.5))
                    self?.update()
                }
            }
        case .play(let entry):
            guard let crate = entry.playlist ?? music.nowPlaying else { return false }
            await music.play(crate.orderedEntries, startingAt: entry)
        }
        return true
    }

    /// Re-runs `update` whenever playback starts or stops.
    private func watchMusic() {
        if music.isPlaying { lastPlayingAt = Date() }
        withObservationTracking {
            _ = music.isPlaying
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Remember the moment it stopped as "just playing", so a blip doesn't count as a stop.
                if !self.music.isPlaying { self.lastPlayingAt = Date() }
                self.update()
                self.watchMusic()
                // Coming back after a short stop: re-check once the 3 s have passed.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3.2))
                    self?.update()
                }
            }
        }
    }

    /// How long setting-only standby keeps listening after "Hey Selector, pause", so a spoken
    /// "play the music" can still be heard.
    static let voicePauseHold: TimeInterval = 120

    /// When the music last played (or the moment it stopped).
    @ObservationIgnored private var lastPlayingAt = Date.distantPast

    /// Switching the audio session over for the mic interrupts the music player. If the music was
    /// playing and that's what stopped it, start it again.
    private func rescueMusic(ifItWasPlaying wasPlaying: Bool) {
        guard wasPlaying else { return }
        Task { [weak self] in
            for delay in [0.5, 1.2] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, self.session == nil else { return }
                let status = ApplicationMusicPlayer.shared.state.playbackStatus
                guard status == .interrupted || status == .paused else { return }
                voiceLog("music was \(status) by the mic switching on; resuming")
                try? await ApplicationMusicPlayer.shared.play()
            }
        }
    }
}

/// A slow estimate of the quiet level under the music, from the mic's RMS (audio thread safe).
final class AmbientLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var level: Float = 0

    var floor: Float { lock.withLock { level } }

    func add(_ rms: Float) {
        lock.withLock {
            // Falls fast to quiet moments, rises slowly, so speech doesn't pull it up.
            level = level == 0 ? rms : (rms < level ? level * 0.7 + rms * 0.3 : level * 0.995 + rms * 0.005)
        }
    }
}

/// Follows the music's pulse from the mic level: how far the level jumps above its recent average
/// (kicks and snares do, sustained sound doesn't), snapping up fast and easing off. Audio thread safe.
final class BeatFollower: @unchecked Sendable {
    private let lock = NSLock()
    private var average: Float = 0
    private var envelope: Float = 0
    private var count = 0

    /// Mic buffers seen so far.
    var buffers: Int { lock.withLock { count } }

    func add(_ rms: Float) -> Double {
        lock.withLock {
            count += 1
            if count % 200 == 0 {
                voiceLog("standby mic alive: \(count) buffers, level \(String(format: "%.3f", average)), pulse \(String(format: "%.2f", envelope))")
            }
            // About two seconds of memory at the mic's ~23 buffers a second.
            average = average == 0 ? rms : average * 0.98 + rms * 0.02
            let jump = max(0, rms / max(average, 0.0005) - 1)
            let target = min(1, jump * 1.6)
            envelope = target > envelope ? envelope * 0.3 + target * 0.7 : envelope * 0.82
            return Double(envelope)
        }
    }
}
