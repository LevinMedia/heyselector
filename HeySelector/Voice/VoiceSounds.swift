import Foundation

/// Voice mode's switch sounds: a vintage machine's plastic toggle, synthesized once at 24 kHz mono
/// (the voice engine's speaker rate), so there are no audio files to ship and they play through
/// echo cancellation like the voice does. Going into voice is the switch pressed down and let up;
/// coming out is a single press down.
enum VoiceSounds {
    private static let rate = 24_000.0

    /// Into voice: down, then up.
    static let enter = sequence([(click(.down), 0), (click(.up), 0.105)])
    /// Out of voice: down.
    static let exit = sequence([(click(.down), 0)])
    /// The mic switch: a small latching button, quieter than the voice switch. Muting is a duller,
    /// damped click (pressed in); unmuting a brighter one (popping back out).
    static let mute = click(.latchIn)
    static let unmute = click(.latchOut)
    static var enterDuration: TimeInterval { Double(enter.count) / rate }
    static var exitDuration: TimeInterval { Double(exit.count) / rate }

    private enum Stroke { case down, up, latchIn, latchOut }

    /// One click of a plastic switch: a burst of noise a couple of milliseconds long, rung through
    /// two resonances (the hollow "tock" of the housing, and the sharper tick of the contact), dying
    /// away in a few tens of milliseconds. Pressing down is heavier and lower; letting up is lighter.
    private static func click(_ stroke: Stroke) -> [Float] {
        let length = Int(rate * 0.07)
        var noise = Noise(seed: stroke == .down || stroke == .latchIn ? 0x5EED : 0xC11C)
        let burst = Int(rate * (stroke == .down ? 0.0025 : stroke == .latchIn ? 0.0015 : 0.0018))
        let excitation: [Double] = (0..<length).map { n in
            n < burst ? noise.next() * (1 - Double(n) / Double(burst)) : 0
        }
        // Housing, contact: centre frequency, resonance (Q), level, decay time.
        let bodies: [(Double, Double, Double, Double)] = switch stroke {
        case .down: [(620, 7, 1.0, 0.032), (2_350, 11, 0.55, 0.014)]
        case .up: [(880, 7, 0.7, 0.022), (3_300, 12, 0.5, 0.010)]
        // A small plastic button: less housing, shorter ring.
        case .latchIn: [(440, 6, 0.9, 0.018), (1_900, 9, 0.35, 0.007)]
        case .latchOut: [(1_050, 8, 0.6, 0.014), (3_800, 12, 0.45, 0.006)]
        }
        var out = [Double](repeating: 0, count: length)
        for (frequency, q, level, decay) in bodies {
            var filter = BandPass(frequency: frequency, q: q, rate: rate)
            for n in 0..<length {
                let t = Double(n) / rate
                out[n] += filter.process(excitation[n]) * level * exp(-t / decay)
            }
        }
        // A whisper of low thump on the press, the finger landing.
        if stroke == .down {
            for n in 0..<Int(rate * 0.02) {
                let t = Double(n) / rate
                out[n] += 0.25 * sin(2 * .pi * 140 * t) * exp(-t / 0.006)
            }
        }
        let peak: Float = switch stroke {
        case .down: 0.5
        case .up: 0.36
        case .latchIn, .latchOut: 0.3
        }
        return normalized(out.map(Float.init), peak: peak)
    }

    /// Clicks laid out in time: (sound, start in seconds).
    private static func sequence(_ parts: [([Float], Double)]) -> [Float] {
        let total = parts.map { Int($0.1 * rate) + $0.0.count }.max() ?? 0
        var out = [Float](repeating: 0, count: total)
        for (sound, start) in parts {
            let offset = Int(start * rate)
            for (index, sample) in sound.enumerated() { out[offset + index] += sample }
        }
        return out
    }

    private static func normalized(_ samples: [Float], peak: Float) -> [Float] {
        let loudest = samples.reduce(0) { max($0, abs($1)) }
        guard loudest > 0 else { return samples }
        let gain = peak / loudest
        return samples.map { $0 * gain }
    }

    /// Repeatable white noise, so the switch sounds the same every time.
    private struct Noise {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53) * 2 - 1
        }
    }

    /// A two-pole band-pass filter (the RBJ cookbook's constant-peak form).
    private struct BandPass {
        let b0, b2, a1, a2: Double
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

        init(frequency: Double, q: Double, rate: Double) {
            let w = 2 * .pi * frequency / rate
            let alpha = sin(w) / (2 * q)
            let a0 = 1 + alpha
            b0 = alpha / a0
            b2 = -alpha / a0
            a1 = -2 * cos(w) / a0
            a2 = (1 - alpha) / a0
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x
            y2 = y1; y1 = y
            return y
        }
    }
}
