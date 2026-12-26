#if DEBUG
import SwiftUI

/// Debug builds launched with -HSHandsFreeDemo open hands-free mode on a scripted turn, so the
/// screen's type and motion can be checked without a microphone, ChatGPT, or Apple Music.
struct HandsFreeDemo: View {
    @State private var state = HandsFreeState()

    var body: some View {
        HandsFreeView(state: state, spectrum: {
            state.muted ? .init(levels: Array(repeating: 0, count: LEDSpectrum.columns), peaks: Array(repeating: 0, count: LEDSpectrum.columns))
                : Self.fakeSpectrum(phase: state.phase)
        },
                      onToggleMute: {
                          state.muted.toggle()
                          state.label = state.muted ? "Microphone off" : "Listening"
                      }, onType: {}, onEnd: {})
            .task { await run() }
    }

    private func line(_ kind: PlaylistGenerator.StatusLine.Kind, _ text: String) {
        state.readout.append(ReadoutLine(kind: kind, text: text))
    }

    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func run() async {
        // A frozen frame for screenshots: -HSHandsFreeDemoStep <n> stops the script after step n.
        let stopAfter = UserDefaults.standard.object(forKey: "HSHandsFreeDemoStep") as? Int ?? .max
        var step = 0
        func next() -> Bool { step += 1; return step <= stopAfter }
        if ProcessInfo.processInfo.arguments.contains("-HSHandsFreeMuted") {
            state.muted = true
            state.label = "Microphone off"
            return
        }
        while true {
            state = HandsFreeState()
            await wait(1.6)
            guard next() else { return }
            for word in "Can you make me a crate of heavy roots reggae for a late night drive".split(separator: " ") {
                state.userWords += (state.userWords.isEmpty ? "" : " ") + word
                await wait(0.16)
            }
            await wait(0.8)
            guard next() else { return }
            state.phase = .working
            state.label = "Heard"
            state.startedAt = Date()
            await wait(0.7)
            state.label = "Thinking"
            line(.thought, "Mapping the late-night roots sound")
            await wait(1.2)
            guard next() else { return }
            state.label = "Searching"
            state.counter = "1"
            line(.search, "essential roots reggae 1970s deep cuts")
            await wait(1.4)
            state.counter = "2"
            line(.search, "Burning Spear Marcus Garvey album tracks")
            await wait(1.0)
            state.selectorWords = "Ooh, heavyweight roots for the night road. Let me pull some tunes."
            await wait(1.4)
            guard next() else { return }
            state.label = "Picking"
            state.counter = nil
            line(.thought, "Balancing classics with dub plates")
            await wait(0.9)
            line(.name, "")
            let name = "Needle in the Bassline"
            for count in 1...name.count {
                state.readout[state.readout.count - 1].text = String(name.prefix(count))
                await wait(0.04)
            }
            await wait(0.5)
            line(.note, "")
            let note = "Opening with the Abyssinians to set the spiritual tone, then dropping into Culture and the Congos before Burning Spear carries the middle of the night"
            var written = ""
            for word in note.split(separator: " ") {
                written += (written.isEmpty ? "" : " ") + word
                state.readout[state.readout.count - 1].text = written
                await wait(0.09)
            }
            guard next() else { return }
            let picks = ["The Abyssinians — Satta Massagana", "Culture — Two Sevens Clash", "The Congos — Fisherman",
                         "Burning Spear — Marcus Garvey", "Johnny Clarke — None Shall Escape the Judgement"]
            for (index, pick) in picks.enumerated() {
                state.counter = "\(index + 1)"
                line(.pick, pick)
                await wait(0.7)
            }
            guard next() else { return }
            state.label = "Matching"
            for done in 1...5 {
                state.counter = "\(done)/5"
                if done == 5 { line(.missing, picks[4]) } else { line(.found, picks[done - 1]) }
                await wait(0.45)
            }
            await wait(0.6)
            guard next() else { return }
            state.phase = .speaking
            state.label = "Speaking"
            state.counter = nil
            state.selectorWords = "Here's Needle in the Bassline: twenty heavyweight roots tunes, Satta Massagana to Marcus Garvey, sequenced for the long way home."
            await wait(5)
            guard next() else { return }
        }
    }

    /// Bars that look like a voice: a moving formant hump while listening or speaking.
    private static func fakeSpectrum(phase: HandsFreeState.Phase) -> SpectrumAnalyzer.Snapshot? {
        guard phase == .listening || phase == .speaking else { return nil }
        let t = Date().timeIntervalSinceReferenceDate
        let levels = (0..<LEDSpectrum.columns).map { band -> Float in
            let center = 5 + 2.5 * sin(t * 1.3)
            let hump = exp(-pow(Double(band) - center, 2) / 10)
            let flutter = 0.5 + 0.5 * sin(t * 9 + Double(band) * 1.7) * sin(t * 4.3 + Double(band))
            return Float(min(1, hump * (0.55 + 0.45 * flutter) + 0.08))
        }
        return .init(levels: levels, peaks: levels.map { min(1, $0 + 0.1) })
    }
}
#endif
