import Foundation

/// The LED panel's show while the selector thinks: geometry lit across the whole matrix (stripes,
/// rings, a radar sweep, a snake…), so it can't be mistaken for sound, which always rises from
/// the bottom. Each quiet stretch gets one figure, with freshly randomized speed, direction and
/// size, held until there's sound again; the next stretch gets a different one. Figures that
/// have a centre use the middle of the panel, so everything stays symmetrical.
final class IdleShow {
    enum Kind: CaseIterable {
        /// Diagonal stripes marching across.
        case stripes
        /// Square outlines growing out from a point.
        case squares
        /// Diamond outlines growing out from a point.
        case diamonds
        /// A line sweeping round the centre with a fading trail, like radar.
        case radar
        /// A checkerboard of blocks that flips.
        case checker
        /// A snake tracing back and forth across the panel.
        case snake
        /// A horizontal line sliding up and down with a trail.
        case scan
        /// A cross that turns between + and ×.
        case cross
    }

    let columns: Int
    let rows: Int
    private var generator: any RandomNumberGenerator
    private var current: Figure
    private var lastFrame: TimeInterval?
    private var figureStarted: TimeInterval?
    /// Home's rhythm: a new figure every this many seconds, cut straight in (no crossfade).
    /// Nil is hands-free mode's: one figure per quiet stretch.
    var cycle: TimeInterval?
    /// A pause in frames this long means the panel showed sound in between.
    private let quietGap: TimeInterval = 0.2

    /// The figure showing now (for tests).
    var kind: Kind { current.kind }

    private struct Figure {
        let kind: Kind
        let p: [Double] // randomized parameters, meaning depends on kind
    }

    /// `generator` is injectable so tests can be repeatable; the app uses the system's.
    init(columns: Int = 16, rows: Int = 12, generator: any RandomNumberGenerator = SystemRandomNumberGenerator()) {
        self.columns = columns
        self.rows = rows
        self.generator = generator
        current = Figure(kind: .stripes, p: [])
        current = makeFigure(excluding: nil)
    }

    /// Brightness 0...1 for every LED at time `t`, row by row from the bottom
    /// (`cells[row * columns + column]`). Only differences in `t` matter.
    func frame(at t: TimeInterval) -> [Float] {
        // Frames only stop coming while the panel shows sound; coming back from that is a new
        // quiet stretch, so a new figure.
        if let lastFrame, t - lastFrame > quietGap {
            current = makeFigure(excluding: current.kind)
            figureStarted = t
        }
        if let cycle, let started = figureStarted, t - started >= cycle {
            current = makeFigure(excluding: current.kind)
            figureStarted = t
        }
        if figureStarted == nil { figureStarted = t }
        lastFrame = t
        return render(current, t: t).map { Float(min(max($0, 0), 1)) }
    }

    // MARK: Figures

    private func makeFigure(excluding kind: Kind?) -> Figure {
        let kinds = Kind.allCases.filter { $0 != kind }
        let chosen = kinds[Int(random(0, Double(kinds.count))) % kinds.count]
        let sign: Double = random(0, 1) < 0.5 ? -1 : 1
        // The exact middle of the panel (between LEDs on an even grid), so figures stay symmetrical.
        let (cx, cy) = (Double(columns - 1) / 2, Double(rows - 1) / 2)
        let p: [Double]
        switch chosen {
        case .stripes:
            // slope (rise per column), spacing, speed, thickness
            p = [[1, -1, 0.5, -0.5, 2, -2].randomElement(using: &generator)!, random(3, 6), random(2, 6) * sign, random(0.9, 1.6)]
        case .squares, .diamonds:
            // centre x, centre y, spacing, speed
            p = [cx, cy, random(3, 5.5), random(2.5, 6) * sign]
        case .radar:
            // centre x, centre y, turns per second, trail (radians)
            p = [cx, cy, random(0.25, 0.7) * sign, random(1.2, 2.6)]
        case .checker:
            // block size, flips per second, drift (columns per second)
            p = [Double(Int(random(1, 4))), random(0.8, 2.2), random(0, 2.5) * sign]
        case .snake:
            // speed (cells per second), length, by rows (1) or columns (0)
            p = [random(18, 40), random(8, 22), random(0, 1) < 0.5 ? 1 : 0]
        case .scan:
            // speed (rows per second), trail rows, starting phase
            p = [random(5, 11), random(1.5, 3.5), random(0, 2 * .pi)]
        case .cross:
            // centre x, centre y, turns per second, arm thickness
            p = [cx, cy, random(0.08, 0.25) * sign, random(0.5, 0.9)]
        }
        return Figure(kind: chosen, p: p)
    }

    private func render(_ figure: Figure, t: TimeInterval) -> [Double] {
        let p = figure.p
        var cells = [Double](repeating: 0, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let (x, y) = (Double(column), Double(row))
                let value: Double
                switch figure.kind {
                case .stripes:
                    let position = (y - x * p[0]) / p[1] - t * p[2] / p[1]
                    value = Self.band(position - floor(position), width: p[3] / p[1])
                case .squares, .diamonds:
                    let (dx, dy) = (abs(x - p[0]), abs(y - p[1]))
                    let distance = figure.kind == .squares ? max(dx, dy) : (dx + dy) * 0.7
                    let ring = (distance - t * p[3]) / p[2]
                    value = Self.band(ring - floor(ring), width: 0.9 / p[2]) * max(0.3, 1 - distance / 14)
                case .radar:
                    let angle = atan2(y - p[1], x - p[0])
                    let sweep = t * p[2] * 2 * .pi
                    var behind = (p[2] > 0 ? sweep - angle : angle - sweep).truncatingRemainder(dividingBy: 2 * .pi)
                    if behind < 0 { behind += 2 * .pi }
                    value = behind < p[3] ? 1 - behind / p[3] : 0
                case .checker:
                    let size = p[0]
                    let shifted = floor((x + t * p[2]) / size) + floor(y / size) + floor(t * p[1])
                    value = Int(shifted).isMultiple(of: 2) ? 0.85 : 0
                case .snake:
                    let index = p[2] == 1
                        ? (row.isMultiple(of: 2) ? row * columns + column : row * columns + (columns - 1 - column))
                        : (column.isMultiple(of: 2) ? column * rows + row : column * rows + (rows - 1 - row))
                    let total = Double(columns * rows)
                    let head = (t * p[0]).truncatingRemainder(dividingBy: total)
                    var behind = head - Double(index)
                    if behind < 0 { behind += total }
                    value = behind < p[1] ? 1 - behind / p[1] : 0
                case .scan:
                    // A triangle wave, so the line bounces off the top and bottom.
                    let span = Double(rows - 1)
                    let phase = (t * p[0] / span + p[2]).truncatingRemainder(dividingBy: 2)
                    let line = (phase < 1 ? phase : 2 - phase) * span
                    let behind = abs(y - line)
                    value = behind < 0.5 ? 1 : max(0, 0.55 - behind / (p[1] * 2))
                case .cross:
                    let angle = t * p[2] * 2 * .pi
                    let (dx, dy) = (x - p[0], y - p[1])
                    let along1 = abs(dx * sin(angle) - dy * cos(angle))
                    let along2 = abs(dx * cos(angle) + dy * sin(angle))
                    value = min(along1, along2) < p[3] ? 1 : 0
                }
                cells[row * columns + column] = value
            }
        }
        return cells
    }

    /// 1 inside the first `width` of a repeating 0..<1 position, 0 outside: crisp lines.
    private static func band(_ position: Double, width: Double) -> Double {
        position < width ? 1 : 0
    }

    private func random(_ low: Double, _ high: Double) -> Double {
        Double.random(in: low..<high, using: &generator)
    }
}
