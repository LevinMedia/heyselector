import Accelerate
import SwiftUI

/// Splits audio into a handful of bands across the spectrum (80 Hz to 8 kHz, spaced like hearing),
/// for the LED analyzer. Feed it from any thread; read a snapshot on the main thread.
final class SpectrumAnalyzer: @unchecked Sendable {
    struct Snapshot {
        var levels: [Float]
        var peaks: [Float]
    }

    let bandCount: Int
    private let size = 1024
    private let fft: vDSP.FFT<DSPSplitComplex>?
    private let window: [Float]
    private let lock = NSLock()
    private var pending: [Float] = []
    private var levels: [Float]
    private var peaks: [Float]
    private var peakHeldUntil: [Date]
    /// The loudest band lately, in dB, so quiet speech and loud replies both fill the display.
    private var reference: Float = -20
    private var lastFrame = Date.distantPast
    private var lastRead = Date()

    init(bands: Int = 16) {
        bandCount = bands
        levels = Array(repeating: 0, count: bands)
        peaks = Array(repeating: 0, count: bands)
        peakHeldUntil = Array(repeating: .distantPast, count: bands)
        fft = vDSP.FFT(log2n: 10, radix: .radix2, ofType: DSPSplitComplex.self)
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 1024, isHalfWindow: false)
    }

    /// Mono samples at `sampleRate`.
    func add(_ samples: [Float], sampleRate: Double) {
        lock.withLock {
            pending.append(contentsOf: samples)
            while pending.count >= size {
                analyze(Array(pending.prefix(size)), sampleRate: sampleRate)
                pending.removeFirst(size / 2)
            }
            if pending.count > size * 4 { pending.removeFirst(pending.count - size) }
        }
    }

    /// Current levels and peak-hold caps (0...1). Bars fall away on their own when the sound stops.
    func snapshot() -> Snapshot {
        lock.withLock {
            let now = Date()
            let elapsed = Float(min(now.timeIntervalSince(lastRead), 0.25))
            lastRead = now
            if now.timeIntervalSince(lastFrame) > 0.08 {
                let fall = powf(0.02, elapsed) // about a third of a second to empty
                levels = levels.map { $0 * fall }
            }
            for band in 0..<bandCount where now > peakHeldUntil[band] {
                peaks[band] = max(levels[band], peaks[band] - elapsed * 0.9)
            }
            return Snapshot(levels: levels, peaks: peaks)
        }
    }

    private func analyze(_ frame: [Float], sampleRate: Double) {
        guard let fft else { return }
        let half = size / 2
        let windowed = vDSP.multiply(frame, window)
        let loudness = sqrt(vDSP.meanSquare(frame))
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPart in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPart in
                var split = DSPSplitComplex(realp: realPart.baseAddress!, imagp: imaginaryPart.baseAddress!)
                windowed.withUnsafeBufferPointer { samples in
                    samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                fft.forward(input: split, output: &split)
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
            }
        }

        let binWidth = sampleRate / Double(size)
        let low = 80.0
        let high = min(8_000, sampleRate / 2)
        var decibels = [Float](repeating: -120, count: bandCount)
        for band in 0..<bandCount {
            let from = low * pow(high / low, Double(band) / Double(bandCount))
            let to = low * pow(high / low, Double(band + 1) / Double(bandCount))
            let first = max(1, Int(from / binWidth))
            let last = max(first, min(half - 1, Int(to / binWidth)))
            var sum: Float = 0
            for bin in first...last { sum += power[bin] }
            decibels[band] = 10 * log10f(sum / Float(last - first + 1) + 1e-12)
        }
        let loudest = decibels.max() ?? -120
        // Follows the loudest band up at once and back down slowly.
        reference = loudest > reference ? loudest : reference - 0.15
        let range: Float = 42
        let now = Date()
        for band in 0..<bandCount {
            // Below a whisper, show nothing rather than amplified hiss.
            let level = loudness < 0.004 ? 0 : max(0, min(1, (decibels[band] - (reference - range)) / range))
            levels[band] = max(level, levels[band] * 0.8)
            if levels[band] >= peaks[band] {
                peaks[band] = levels[band]
                peakHeldUntil[band] = now.addingTimeInterval(0.45)
            }
        }
        lastFrame = now
    }
}

/// A vintage hi-fi LED spectrum analyzer: columns of lit segments across the spectrum in the
/// brand gradient (the playback track's colours), with peak caps that hang, then drop. While
/// the selector is thinking it runs an endless, randomized idle show instead.
struct LEDSpectrum: View {
    /// Reads the current bands; nil shows the idle sweep.
    var read: () -> SpectrumAnalyzer.Snapshot?
    /// With nothing to measure: a new figure every this many seconds (home), or nil for one
    /// figure per quiet stretch (hands-free).
    var idleCycle: TimeInterval? = nil
    /// The panel is square: this many columns, and as many rows (`segments`).
    static let columns = 12
    var segments = 12
    /// The endless pattern show while there's nothing to measure.
    @State private var idle = IdleShow(columns: LEDSpectrum.columns, rows: LEDSpectrum.columns)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            // Sound draws bars; with nothing to measure, the panel runs its geometric idle show.
            let cells = read().map { bars($0) } ?? {
                idle.cycle = idleCycle
                return idle.frame(at: t).map { 0.07 + 0.78 * Double($0) }
            }()
            ZStack {
                panel(cells).blur(radius: 7).opacity(0.65) // the LEDs' glow
                panel(cells)
            }
        }
        .accessibilityHidden(true)
    }

    /// A spectrum as LED opacities: each column lit from the bottom to its level, its peak cap
    /// held above, the rest dark.
    private func bars(_ snapshot: SpectrumAnalyzer.Snapshot) -> [Double] {
        let columns = snapshot.levels.count
        var cells = [Double](repeating: 0.07, count: columns * segments)
        for column in 0..<columns {
            let lit = Int((snapshot.levels[column] * Float(segments)).rounded())
            let peak = min(segments - 1, Int(snapshot.peaks[column] * Float(segments - 1)))
            for row in 0..<segments {
                let cap = snapshot.peaks[column] > 0.04 && row == peak
                cells[row * columns + column] = row < lit ? 1 : cap ? 0.9 : 0.07
            }
        }
        return cells
    }

    /// The LED matrix: opacity for every segment, row by row from the bottom. Square LEDs with
    /// even gaps, centred in whatever space it's given.
    private func panel(_ cells: [Double]) -> some View {
        Canvas { context, size in
            let columns = Self.columns
            let rows = cells.count / columns
            guard rows > 0 else { return }
            // One LED size for both directions, so they're square whatever the frame.
            let pitch = min(size.width / CGFloat(columns), size.height / CGFloat(rows))
            let gap = pitch * 0.2
            let side = pitch - gap
            let width = side, height = side, rowGap = gap
            let insetX = (size.width - (CGFloat(columns) * pitch - gap)) / 2
            let insetY = (size.height - (CGFloat(rows) * pitch - gap)) / 2
            for column in 0..<columns {
                let color = Self.brand(at: Double(column) / Double(columns - 1))
                let x = insetX + CGFloat(column) * (width + gap)
                for row in 0..<rows {
                    let y = size.height - insetY - CGFloat(row + 1) * height - CGFloat(row) * rowGap
                    let rect = CGRect(x: x, y: y, width: width, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: height * 0.25),
                                 with: .color(color.opacity(cells[row * columns + column])))
                }
            }
        }
    }

    /// The brand gradient (violet, pink, gold) at 0...1, the same as the playback track's.
    static func brand(at position: Double) -> Color {
        let stops: [(Double, Double, Double)] = [(0.353, 0.247, 0.949), (0.949, 0.302, 0.702), (1.0, 0.8, 0.451)]
        let scaled = min(max(position, 0), 1) * Double(stops.count - 1)
        let index = min(Int(scaled), stops.count - 2)
        let f = scaled - Double(index)
        let (a, b) = (stops[index], stops[index + 1])
        return Color(red: a.0 + (b.0 - a.0) * f, green: a.1 + (b.1 - a.1) * f, blue: a.2 + (b.2 - a.2) * f)
    }
}
