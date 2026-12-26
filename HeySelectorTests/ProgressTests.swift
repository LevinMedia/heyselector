import Testing
@testable import HeySelector

struct TrackPickParsingTests {
    @Test func readsFinishedPairsFromUnfinishedJSON() {
        let partial = #"{"name":"Lagos Nights","tracks":[{"artist":"Fela Kuti","title":"Water No Get Enemy","version_note":"","bpm":0,"energy":0.6},{"artist":"Tony Allen","title":"Asiko (In a Hu"#
        #expect(PlaylistGenerator.picks(in: partial) == ["Fela Kuti \u{2014} Water No Get Enemy"])
    }

    @Test func handlesEscapedQuotesAndSpacing() {
        let json = #"{"tracks": [ { "artist": "Prince", "title": "Sign \"O\" the Times" } ]"#
        #expect(PlaylistGenerator.picks(in: json) == ["Prince \u{2014} Sign \"O\" the Times"])
    }

    @Test func nothingYet() {
        #expect(PlaylistGenerator.picks(in: #"{"name":"Lag"#).isEmpty)
    }
}

struct PartialFieldTests {
    @Test func readsAStringStillBeingWritten() {
        let json = #"{"name":"Lagos Nights","description":"Late","message":"Started with Fela because \"Water"#
        #expect(PlaylistGenerator.partialString("name", in: json) == "Lagos Nights")
        #expect(PlaylistGenerator.partialString("message", in: json) == "Started with Fela because \"Water")
        #expect(PlaylistGenerator.partialString("sources", in: json) == nil)
    }

    @Test func previewKeepsTheEnd() {
        #expect(PlaylistGenerator.preview("one two three") == "one two three")
        #expect(PlaylistGenerator.preview("a b c d e f g h i j k") == "\u{2026}c d e f g h i j k")
    }
}
