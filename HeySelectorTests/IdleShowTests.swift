import Foundation
import Testing
@testable import HeySelector

/// A repeatable generator so the test sees the same show every run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct IdleShowTests {
    @Test func staysInRangeAndKeepsMoving() {
        let show = IdleShow(columns: 16, rows: 12, generator: SeededGenerator(state: 42))
        var frames: [[Float]] = []
        for frame in 0..<(30 * 120) { // two minutes at 30 fps
            let cells = show.frame(at: Double(frame) / 30)
            #expect(cells.count == 16 * 12)
            #expect(cells.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
            frames.append(cells)
        }
        // Never frozen: every two seconds holds some movement (a checkerboard holds still
        // between flips, so frame-to-frame changes alone would be too strict).
        for start in stride(from: 0, to: frames.count - 60, by: 60) {
            let window = frames[start..<(start + 60)]
            #expect(Set(window.map { $0.map { Int($0 * 1000) } }).count > 1)
        }
    }

    /// Sound always lights a column from the bottom up. The idle show is geometric: across a run
    /// it lights cells with dark cells below them, which a spectrum never does.
    @Test func looksGeometricNotLikeSound() {
        let show = IdleShow(columns: 16, rows: 12, generator: SeededGenerator(state: 7))
        var floating = 0
        for frame in stride(from: 0, to: 30 * 60, by: 15) {
            let cells = show.frame(at: Double(frame) / 30)
            for column in 0..<16 {
                for row in 1..<12 where cells[row * 16 + column] > 0.6 && cells[(row - 1) * 16 + column] < 0.1 {
                    floating += 1
                }
            }
        }
        #expect(floating > 50)
    }

    @Test func differentRunsLookDifferent() {
        let a = IdleShow(generator: SeededGenerator(state: 1))
        let b = IdleShow(generator: SeededGenerator(state: 2))
        let frameA = (0..<300).map { a.frame(at: Double($0) / 30) }.last!
        let frameB = (0..<300).map { b.frame(at: Double($0) / 30) }.last!
        #expect(frameA != frameB)
    }

    @Test func oneFigurePerQuietStretch() {
        let show = IdleShow(generator: SeededGenerator(state: 3))
        _ = show.frame(at: 0)
        let first = show.kind
        // A whole minute of thinking: the figure holds.
        for frame in 1...(30 * 60) {
            _ = show.frame(at: Double(frame) / 30)
            #expect(show.kind == first)
        }
        // Sound in between (no frames for a second), then quiet again: a different figure.
        _ = show.frame(at: 61)
        #expect(show.kind != first)
    }

    /// Figures with a centre are symmetrical: mirrored left to right and top to bottom, every
    /// LED matches (radar and cross turn, so check the rings).
    @Test func ringsAreCentred() {
        for seed in 0..<40 {
            let show = IdleShow(generator: SeededGenerator(state: UInt64(seed)))
            let cells = show.frame(at: 1.3)
            guard show.kind == .squares || show.kind == .diamonds else { continue }
            for row in 0..<12 {
                for column in 0..<16 {
                    #expect(cells[row * 16 + column] == cells[row * 16 + (15 - column)])
                    #expect(cells[row * 16 + column] == cells[(11 - row) * 16 + column])
                }
            }
        }
    }

    /// Home's rhythm: a hard cut to a new figure every 8 seconds, holding steady in between.
    @Test func homeCyclesEveryEightSeconds() {
        let show = IdleShow(generator: SeededGenerator(state: 9))
        show.cycle = 8
        _ = show.frame(at: 0)
        var kinds = [show.kind]
        for frame in 1...(30 * 33) {
            let t = Double(frame) / 30
            _ = show.frame(at: t)
            if show.kind != kinds.last { kinds.append(show.kind) }
        }
        // 0, 8, 16, 24, 32 seconds: five figures, each different from the one before.
        #expect(kinds.count == 5)
    }
}
