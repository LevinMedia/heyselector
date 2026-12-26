import Foundation
import Testing
@testable import HeySelector

struct SpectrumTests {
    /// The band a frequency falls in, with the analyzer's spacing (80 Hz to 8 kHz, logarithmic, 16 bands).
    private func band(for frequency: Double) -> Int {
        Int(Double(16) * log(frequency / 80) / log(8_000 / 80))
    }

    @Test(arguments: [200.0, 1_000.0, 4_000.0])
    func aToneLightsItsOwnColumn(_ frequency: Double) {
        let analyzer = SpectrumAnalyzer()
        let rate = 16_000.0
        let tone = (0..<8_192).map { Float(0.3 * sin(2 * .pi * frequency * Double($0) / rate)) }
        analyzer.add(tone, sampleRate: rate)
        let levels = analyzer.snapshot().levels
        let loudest = levels.indices.max { levels[$0] < levels[$1] }!
        #expect(abs(loudest - band(for: frequency)) <= 1)
        #expect(levels[loudest] > 0.8)
    }

    @Test func silenceShowsNothing() {
        let analyzer = SpectrumAnalyzer()
        analyzer.add([Float](repeating: 0, count: 4_096), sampleRate: 16_000)
        #expect(analyzer.snapshot().levels.allSatisfy { $0 == 0 })
    }
}
