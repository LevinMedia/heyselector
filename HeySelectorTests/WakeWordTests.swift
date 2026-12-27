import AVFAudio
import Testing
@testable import HeySelector

/// A small crate, matched in Apple Music except for the last song.
private func fixtureCrate() -> [PlaylistEntry] {
    let songs: [(String, String, String?)] = [
        ("Kanye West", "Gold Digger", "1"),
        ("Chronixx", "Skankin' Sweet", "2"),
        ("Sister Nancy", "Bam Bam", "3"),
        ("Burial", "Archangel", nil),
    ]
    return songs.enumerated().map { index, song in
        let entry = PlaylistEntry(position: index, artist: song.0, title: song.1, versionNote: "")
        entry.appleMusicID = song.2
        return entry
    }
}

struct PlaybackCommandTests {
    let crate = fixtureCrate()

    @Test(arguments: ["next", "Next.", "skip this", "skip", "next song", "can you skip this one please"])
    func next(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: crate) == .next)
    }

    @Test(arguments: ["go back", "previous", "Previous song", "last one"])
    func previous(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: crate) == .previous)
    }

    @Test(arguments: ["restart", "from the top", "Start over.", "run it back"])
    func restart(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: crate) == .restart)
    }

    @Test(arguments: ["play Gold Digger", "Play gold digger by kanye", "play gold digger by Kanye West",
                      "put on Gold Digger."])
    func playNamedSong(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: crate) == .play(crate[0]))
    }

    /// Misheard plurals and the like still find the song now.
    @Test func forgivesAMisheardLetter() {
        #expect(PlaybackCommand.parse("play gold diggers", entries: crate) == .play(crate[0]))
    }

    @Test func playWithPunctuationInTitle() {
        #expect(PlaybackCommand.parse("play skankin sweet", entries: crate) == .play(crate[1]))
    }

    @Test(arguments: ["something darker", "play something darker", "play gold", "play archangel",
                      "next week's crate", "play bam bam by kanye", "", "skip the intro on the next one"])
    func otherRequestsGoToTheSelector(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: crate) == nil)
    }

    /// A title ending in "by" is a song, not a cut-off "title by artist".
    @Test func titleEndingInBy() {
        let entries = fixtureCrate()
        let pharcyde = PlaylistEntry(position: entries.count, artist: "The Pharcyde", title: "Passin' Me By", versionNote: "")
        pharcyde.appleMusicID = "5"
        let crate = entries + [pharcyde]
        #expect(PlaybackCommand.parse("play Passin' Me By", entries: crate) == .play(pharcyde))
        #expect(PlaybackCommand.parse("play passin me by", entries: crate) == .play(pharcyde))
        // A real cut-off still waits for the artist.
        #expect(PlaybackCommand.parse("play gold digger by", entries: crate) == nil)
    }

    @Test func noCrateStillTakesTransportCommands() {
        #expect(PlaybackCommand.parse("next", entries: []) == .next)
        #expect(PlaybackCommand.parse("play Gold Digger", entries: []) == nil)
    }
}

struct WakePhraseTests {
    @Test(arguments: ["Hey Selector", "hey selecta next", "Hay selector, play Gold Digger", "hey selecter",
                      "um hey, selector"])
    func matches(_ heard: String) {
        #expect(WakePhrase.matches(heard))
    }

    @Test(arguments: ["the selector was", "selecta selecta", "big up every selecta", "hey there", "they selected",
                      "I'm a selecta", "call a selecta", "a selector"])
    func doesNotMatch(_ heard: String) {
        #expect(!WakePhrase.matches(heard))
    }

    @Test func stripsTheWakePhrase() {
        #expect(WakePhrase.strip("Hey Selector, play Gold Digger.") == "play Gold Digger")
        #expect(WakePhrase.strip("hey selecta next") == "next")
        #expect(WakePhrase.strip("Hey Selector.") == "")
        #expect(WakePhrase.strip("next please") == nil)
    }

    @Test func wakeThenCommand() {
        let rest = WakePhrase.strip("hey selecta next") ?? ""
        #expect(PlaybackCommand.parse(rest, entries: fixtureCrate()) == .next)
    }
}

struct FastCommandTests {
    @Test(arguments: ["start this track over", "start this over", "Last track", "next track", "skip"])
    func newPhrases(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: []) != nil)
    }

    @Test(arguments: ["", "go", "skip this", "start this", "play gold", "put", "nex"])
    func mightStillBecomeACommand(_ partial: String) {
        #expect(PlaybackCommand.mightBecome(partial))
    }

    @Test(arguments: ["something darker", "make it more upbeat", "who is this"])
    func clearlyARequest(_ partial: String) {
        #expect(!PlaybackCommand.mightBecome(partial))
    }

    @Test func transportVersusSong() {
        #expect(PlaybackCommand.next.isTransport)
        #expect(PlaybackCommand.restart.isTransport)
    }
}

struct LooseStripTests {
    @Test(arguments: [("Hey, select a skip.", "skip"), ("Hey Selectors, next", "next"), ("Hey Selector, skip.", "skip")])
    func stripsHowWhisperWritesIt(_ pair: (String, String)) {
        #expect(WakePhrase.stripLoosely(pair.0) == pair.1)
    }

    @Test func looseSpellingsDontWake() {
        #expect(!WakePhrase.matches("hey select a skip"))
    }
}

struct ResumeCommandTests {
    @Test(arguments: ["play the music", "Play.", "resume", "keep playing", "unpause", "start the music"])
    func resumes(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: []) == .resume)
    }

    @Test func playingASongIsStillASong() {
        let entry = PlaylistEntry(position: 0, artist: "Kanye West", title: "Gold Digger", versionNote: "")
        entry.appleMusicID = "1"
        #expect(PlaybackCommand.parse("play Gold Digger", entries: [entry]) == .play(entry))
        #expect(PlaybackCommand.parse("play it again", entries: [entry]) == .restart)
    }

    @Test func resumeWaitsLongerThanSkip() {
        #expect(!PlaybackCommand.resume.isTransport)
        #expect(PlaybackCommand.next.isTransport)
    }
}

struct PauseAndLooseMatchTests {
    private func crate() -> [PlaylistEntry] {
        let songs = [("Nas", "Made You Look"), ("DJ Quik", "Pitch In OnA Party"), ("Clipse", "Grindin'")]
        return songs.enumerated().map { index, song in
            let entry = PlaylistEntry(position: index, artist: song.0, title: song.1, versionNote: "")
            entry.appleMusicID = "\(index)"
            return entry
        }
    }

    @Test(arguments: ["pause", "stop", "Stop the music.", "hold on", "pause it"])
    func pauses(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: []) == .pause)
        #expect(PlaybackCommand.pause.isTransport)
    }

    @Test(arguments: ["play the DJ quick song", "play DJ Quik", "play something by DJ Quik",
                      "play pitch in on a party", "play pitch in ona party"])
    func findsItByArtistOrHowItSounds(_ said: String) {
        let entries = crate()
        #expect(PlaybackCommand.parse(said, entries: entries) == .play(entries[1]))
    }

    @Test(arguments: ["play something darker", "play the Kanye song", "play Grinding Teeth Blues"])
    func doesntGuessWild(_ said: String) {
        #expect(PlaybackCommand.parse(said, entries: crate()) == nil)
    }
}

struct CutOffArtistTests {
    @Test func aBareByIsntAnArtist() {
        let entries = ["Kanye West", "Jamie Foxx"].enumerated().map { index, artist in
            let entry = PlaylistEntry(position: index, artist: artist, title: "Gold Digger Remix", versionNote: "")
            entry.appleMusicID = "\(index)"
            return entry
        }
        // Still being said: no artist yet, so no pick between the two versions.
        #expect(PlaybackCommand.parse("play gold digger remix by", entries: entries) == nil)
        #expect(PlaybackCommand.parse("play gold digger remix by jamie", entries: entries) == .play(entries[1]))
    }
}

/// Standby's echo canceller needs one device for both mic and speaker. On an external output it
/// can't share with the built-in mic, iOS would pull the music onto the phone speaker instead.
struct StandbyVoiceProcessingTests {
    @Test(arguments: [[AVAudioSession.Port.builtInSpeaker], [.builtInReceiver], [.headphones], [.usbAudio], []])
    func onForPhoneAndWiredOutputs(_ outputs: [AVAudioSession.Port]) {
        #expect(WakeWordController.standbyUsesVoiceProcessing(outputs: outputs, setting: true))
    }

    @Test(arguments: [[AVAudioSession.Port.bluetoothA2DP], [.carAudio], [.bluetoothLE],
                      [.builtInSpeaker, .bluetoothA2DP]])
    func offForBluetoothAndCar(_ outputs: [AVAudioSession.Port]) {
        #expect(!WakeWordController.standbyUsesVoiceProcessing(outputs: outputs, setting: true))
    }

    @Test(arguments: [[AVAudioSession.Port.builtInSpeaker], [.bluetoothA2DP], []])
    func settingOffIsAlwaysOff(_ outputs: [AVAudioSession.Port]) {
        #expect(!WakeWordController.standbyUsesVoiceProcessing(outputs: outputs, setting: false))
    }
}

/// A device coming or going only rebuilds standby (which interrupts the music) when it changes
/// whether standby should use voice processing.
struct StandbyRouteRebuildTests {
    @Test func carConnectsWhileOnTheSpeaker() {
        #expect(WakeWordController.standbyNeedsRebuild(outputs: [.bluetoothA2DP], setting: true, running: true))
    }

    @Test func carDisconnects() {
        #expect(WakeWordController.standbyNeedsRebuild(outputs: [.builtInSpeaker], setting: true, running: false))
    }

    @Test func wiredHeadphonesOnTheSpeaker() {
        #expect(!WakeWordController.standbyNeedsRebuild(outputs: [.headphones], setting: true, running: true))
    }

    @Test func secondBluetoothDeviceWhileOnA2DP() {
        #expect(!WakeWordController.standbyNeedsRebuild(outputs: [.bluetoothA2DP], setting: true, running: false))
    }

    @Test(arguments: [[AVAudioSession.Port.builtInSpeaker], [.bluetoothA2DP], [.carAudio]])
    func settingOffNeverRebuilds(_ outputs: [AVAudioSession.Port]) {
        #expect(!WakeWordController.standbyNeedsRebuild(outputs: outputs, setting: false, running: false))
    }
}
