import SwiftUI

/// Everything hands-free mode shows, as plain values, so the screen can be driven by a live
/// voice session or by a scripted demo.
struct HandsFreeState {
    enum Phase: Equatable {
        case warmingUp
        case listening
        case working
        case speaking
        case stopped
    }

    var phase: Phase = .listening
    /// The instrument label ("Listening", "Searching", "Picking") and its counter ("12", "3/20").
    var label = "Listening"
    var counter: String?
    /// When the turn went to the selector; the readout runs a clock from here.
    var startedAt: Date?
    var readout: [ReadoutLine] = []
    /// The user's words (live while they talk, then what was heard).
    var userWords = ""
    /// The selector's words (its opening read, then its reply).
    var selectorWords = ""
    /// Why the selector's words are on screen instead of spoken, or why voice stopped.
    var notice: String?
    /// The mic is switched off: nothing is heard until it's back on.
    var muted = false
}

/// Hands-free mode, as a piece of hi-fi equipment: the LED analyzer is the meter; under it, a
/// recessed display window carries the status line and a rolling log of what the selector is
/// doing. Language is set in New York, the selector bright and the user dimmer. Everything the
/// instrument measures (status, clock, counters, the log) is in SF Mono. Every block has a
/// fixed frame, so nothing on the screen moves except the content.
struct HandsFreeView: View {
    var state: HandsFreeState
    var spectrum: () -> SpectrumAnalyzer.Snapshot?
    var onTapMeter: () -> Void = {}
    var onToggleMute: () -> Void = {}
    var onType: () -> Void
    var onEnd: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Three lines of caption are held open, so the group barely moves as words come and go.
    @ScaledMetric(relativeTo: .title3) private var captionHeight: CGFloat = 92

    var body: some View {
        GeometryReader { geometry in
            let meterSide = HandsFreeLayout.meterSide(in: geometry.size)
            let cardWidth = meterSide + 40
            VStack(spacing: 0) {
                // The card and its caption are one group, centred between the top of the screen
                // and the top of the mic switch.
                Spacer(minLength: 12)
                ReadoutPanel(state: state) {
                    LEDSpectrum(read: spectrum)
                        .frame(width: meterSide, height: meterSide)
                        .opacity(state.muted && state.phase == .listening ? 0.55
                                 : state.phase == .listening || state.phase == .speaking ? 1 : 0.72)
                        .animation(.easeOut(duration: 0.4), value: state.phase)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onTapMeter)
                        .accessibilityElement()
                        .accessibilityLabel(state.label)
                        .accessibilityHint("Tap to skip the reply or finish talking")
                        .accessibilityAddTraits(.isButton)
                }
                .frame(width: cardWidth)
                HandsFreeCaption(state: state)
                    .frame(width: HandsFreeLayout.cardWidth(in: geometry.size), alignment: .top)
                    .frame(minHeight: captionHeight, alignment: .top)
                    .padding(.top, 30)
                Spacer(minLength: 12)
                HandsFreeControls(muted: state.muted, onToggleMute: onToggleMute, onType: onType, onEnd: onEnd)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity)
            // The window opening a row moves everything under it in the same motion.
            .animation(reduceMotion ? .easeOut(duration: 0.2) : .smooth(duration: 0.5),
                       value: min(state.readout.count, 3))
        }
        // The same stage as home, so hands-free mode feels like part of the app, not a separate room.
        .background(Theme.background)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

}

/// Hands-free mode's words: the selector's once it has any; until then the user's, dimmer;
/// before anyone has spoken, the question.
struct HandsFreeCaption: View {
    var state: HandsFreeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View { caption }


    /// The selector's words once it has any; until then the user's, dimmer; before anyone
    /// has spoken, the question. Swaps blur through, so one voice hands to the other.
    @ViewBuilder
    private var caption: some View {
        let (text, voice) = captionContent
        VStack(spacing: 14) {
            Text(text)
                .font(.system(.title3, design: .serif))
                .foregroundStyle(.white.opacity(voice == .selector ? 0.94 : voice == .user ? 0.66 : 0.34))
                .lineSpacing(4)
                .multilineTextAlignment(.center)
                .lineLimit(5)
                .minimumScaleFactor(0.85)
                .id(voice)
                // The outgoing words leave quickly; the new ones blur in a beat later, so the two
                // never sit on top of each other.
                .transition(reduceMotion ? AnyTransition.opacity : .asymmetric(
                    insertion: AnyTransition(.blurReplace).animation(.smooth(duration: 0.45).delay(0.1)),
                    removal: AnyTransition.opacity.animation(.easeOut(duration: 0.12))))
            if let notice = state.notice {
                Label(notice, systemImage: "speaker.slash")
                    .font(.footnote)
                    .foregroundStyle(Theme.gold.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.45), value: voice)
        .animation(.easeOut(duration: 0.12), value: text)
    }

    private enum Voice { case prompt, user, selector }

    private var captionContent: (String, Voice) {
        if !state.selectorWords.isEmpty { return (state.selectorWords, .selector) }
        if !state.userWords.isEmpty {
            // While they're still talking it's their words as they come; after, it's what was heard.
            return state.phase == .listening ? (state.userWords, .user) : ("\u{201C}\(state.userWords)\u{201D}", .user)
        }
        if state.muted { return ("Tap the mic to talk.", .prompt) }
        return (state.phase == .warmingUp ? "One moment." : "What are we playing?", .prompt)
    }

}

/// Hands-free mode's controls: keyboard bottom left, end bottom right, the mic switch above them.
struct HandsFreeControls: View {
    var muted: Bool
    var onToggleMute: () -> Void
    var onType: () -> Void
    var onEnd: () -> Void

    var body: some View { controls }


    /// Keyboard bottom left, end bottom right, and the mic switch, larger, centered just above them.
    private var controls: some View {
        VStack(spacing: 10) {
            MicSwitch(muted: muted, action: onToggleMute)
            HStack {
                PanelButton(systemName: "keyboard", prominent: false, label: "Type instead", action: onType)
                Spacer()
                PanelButton(systemName: "xmark", prominent: true, label: "End hands-free mode", action: onEnd)
            }
        }
    }
}

/// A round front-panel button.
private struct PanelButton: View {
    let systemName: String
    let prominent: Bool
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 56, height: 56)
                .background {
                    Circle().fill(prominent ? Color.white : Color(white: 0.13))
                    if !prominent { Circle().strokeBorder(.white.opacity(0.08), lineWidth: 0.5) }
                }
                .foregroundStyle(prominent ? .black : .white)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The mic switch. On, it's a quiet panel button; off, the mic is struck through in pink and the
/// ring glows faintly, like a muted channel on a desk.
private struct MicSwitch: View {
    let muted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: muted ? "mic.slash" : "mic")
                .font(.system(size: 27, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 78, height: 78)
                .background {
                    Circle().fill(Color(white: muted ? 0.1 : 0.15))
                    Circle().strokeBorder(muted ? Theme.pink.opacity(0.45) : .white.opacity(0.09), lineWidth: muted ? 1 : 0.5)
                }
                .foregroundStyle(muted ? Theme.pink : .white)
                .shadow(color: Theme.pink.opacity(muted ? 0.25 : 0), radius: 10, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: muted)
        .animation(.snappy(duration: 0.25), value: muted)
        .accessibilityLabel("Microphone")
        .accessibilityValue(muted ? "Off" : "On")
        .accessibilityAddTraits(.isToggle)
    }
}

// MARK: - Readout

/// The display window: a status line (lamp, label, counter, clock) over three rows of log that
/// roll upward as the selector works, the newest typing itself in.
struct ReadoutPanel<Meter: View>: View {
    var state: HandsFreeState
    /// The status line and log under the meter. Off on home, where the card is just the meter;
    /// turning it on grows them out of the card's bottom edge.
    var showsStatus = true
    /// Log rows the window can open to.
    var rows = 3
    @ViewBuilder var meter: Meter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .footnote) private var rowHeight: CGFloat = 22
    @ScaledMetric(relativeTo: .caption) private var headerHeight: CGFloat = 38
    private let rowGap: CGFloat = 7

    /// Rows the window is open to: none while nothing's happened (just the status line), then one
    /// more for each line, up to three; after that it rolls.
    private var openRows: Int { min(state.readout.count, rows) }

    var body: some View {
        VStack(spacing: 0) {
            // The meter sits in the top of the card, behind its own glass, like a deck's display.
            meter
                .padding(20)
            if showsStatus {
            Rectangle()
                .fill(.white.opacity(0.06))
                .frame(height: 0.5)
                .transition(.opacity)
            header
                .padding(.horizontal, 20)
                .frame(height: headerHeight)
                .transition(.opacity)
            }
            if showsStatus && openRows > 0 {
                Rectangle()
                    .fill(.white.opacity(0.06))
                    .frame(height: 0.5)
                    .transition(.opacity)
                log
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .transition(.opacity)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.white.opacity(0.045))
            // A recessed window: the top edge catches a little less light than the bottom.
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.05), .white.opacity(0.11)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    // The status line.

    private var header: some View {
        HStack(spacing: 10) {
            StatusLamp(phase: state.phase, muted: state.muted)
            HStack(spacing: 8) {
                // The label flips over like a split-flap: the old word leaves upward as the new one
                // arrives from below, inside its own line, never overlapping.
                Text(state.label)
                    .textCase(.uppercase)
                    .kerning(1.4)
                    .foregroundStyle(.white.opacity(0.82))
                    .id(state.label)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.push(from: .bottom))
                if let counter = state.counter {
                    Text(counter)
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.42))
                        .contentTransition(.numericText())
                        .transition(.opacity)
                }
            }
            .clipped()
            .animation(.snappy(duration: 0.3), value: state.label)
            .animation(.snappy(duration: 0.25), value: state.counter)
            Spacer(minLength: 8)
            if let startedAt = state.startedAt {
                TurnClock(since: startedAt)
                    .transition(.opacity)
            }
        }
        .font(.system(.caption, design: .monospaced).weight(.medium))
        .lineLimit(1)
        .animation(.easeOut(duration: 0.3), value: state.startedAt == nil)
    }

    // The rolling log.

    /// The log as a strip of tape: the recent lines in one column, pinned to the bottom of the
    /// window. A new line fades in where it lands and the whole strip slides up together, in one
    /// motion; lines leave through the fade at the top edge rather than animating out on their own.
    private var log: some View {
        // Two more than fit, already above the window, so nothing pops at the top edge.
        let lines = Array(state.readout.suffix(rows + 2))
        let window = CGFloat(openRows) * rowHeight + CGFloat(max(openRows - 1, 0)) * rowGap
        let overflowing = state.readout.count > rows
        return VStack(alignment: .leading, spacing: rowGap) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                let age = lines.count - 1 - index // 0 is the newest
                ReadoutRow(line: line, newest: age == 0, animate: !reduceMotion)
                    .frame(height: rowHeight)
                    // Each row keeps its own text, so tall text sizes can't spill into the row above.
                    .clipped()
                    // Older lines dim as they climb.
                    .opacity(age == 0 ? 1 : age == 1 ? 0.62 : 0.34)
                    // A new line starts one row below the window and rides up with the strip,
                    // so it never lands on top of the line that's leaving its slot.
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .offset(y: rowHeight + rowGap).combined(with: .opacity),
                        removal: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: window, alignment: .bottom)
        .clipped()
        .mask {
            LinearGradient(stops: [.init(color: overflowing ? .clear : .black, location: 0),
                                   .init(color: .black, location: overflowing ? 0.3 : 0)],
                           startPoint: .top, endPoint: .bottom)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .smooth(duration: 0.5), value: lines.map(\.id))
    }
}

/// One log row: a tag in its own stop of the brand gradient, then the line. The newest row types
/// itself in behind a lit cursor; the crate's commentary scrolls in from the right like a ticker.
private struct ReadoutRow: View {
    let line: ReadoutLine
    let newest: Bool
    let animate: Bool

    @ScaledMetric(relativeTo: .caption2) private var tagWidth: CGFloat = 54

    var body: some View {
        HStack(spacing: 10) {
            Text(tag)
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .kerning(1)
                .foregroundStyle(tint)
                .frame(width: tagWidth, alignment: .leading)
            Group {
                if line.kind == .note {
                    // Commentary is written faster than it could be read: show its newest words,
                    // entering at the right edge.
                    Text(line.text)
                        .truncationMode(.head)
                        .contentTransition(.identity)
                } else {
                    TypeOnText(text: line.text, animate: animate && newest, cursor: tint)
                }
            }
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(.white.opacity(line.kind == .missing ? 0.45 : 0.86))
            .strikethrough(line.kind == .missing, color: .white.opacity(0.3))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var tag: String {
        switch line.kind {
        case .thought: "THINK"
        case .search: "SEARCH"
        case .name: "TITLE"
        case .note: "NOTES"
        case .pick: "PICK"
        case .found: "FOUND"
        case .missing: "NONE"
        }
    }

    /// Search and thought sit at the violet end, writing and picking in the pinks, finding at gold.
    private var tint: Color {
        switch line.kind {
        case .search: LEDSpectrum.brand(at: 0.0)
        case .thought: LEDSpectrum.brand(at: 0.22)
        case .name, .note: LEDSpectrum.brand(at: 0.5)
        case .pick: LEDSpectrum.brand(at: 0.72)
        case .found: LEDSpectrum.brand(at: 1.0)
        case .missing: .white.opacity(0.35)
        }
    }
}

/// Text that types itself on, a character at a time, behind a small lit block. If the text grows
/// (a name still being written) it carries on from where it was.
private struct TypeOnText: View {
    let text: String
    let animate: Bool
    let cursor: Color

    @State private var shown = 0
    @State private var typing = false

    var body: some View {
        // The cursor is part of the text, so it can only ever sit right after the last letter
        // and travels with the row.
        (Text(animate ? String(text.prefix(shown)) : text)
            + Text(animate && typing ? "\u{2589}" : "").foregroundColor(cursor))
            // Characters change in place; only the row's movement animates. (Letting the text
            // cross-fade while the strip rolls left ghost copies behind.)
            .contentTransition(.identity)
        .onChange(of: animate) { _, now in
            // Taken over by a newer line mid-word: finish at once and switch the cursor off
            // outright, so it isn't left fading on a line that's moving.
            guard !now else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                typing = false
                shown = text.count
            }
        }
        .task(id: text) {
            guard animate else { shown = text.count; typing = false; return }
            if shown > text.count { shown = 0 }
            typing = true
            // Quick enough to read as a display writing, capped so long lines don't drag.
            let step = max(0.008, min(0.024, 0.7 / Double(max(text.count - shown, 1))))
            while shown < text.count {
                try? await Task.sleep(for: .seconds(step))
                if Task.isCancelled { return }
                shown += 1
            }
            try? await Task.sleep(for: .milliseconds(500))
            typing = false
        }
    }
}

/// The status lamp: pink while listening (it brightens as you talk), gold and slowly breathing
/// while the selector works, violet while it speaks, dark when stopped.
private struct StatusLamp: View {
    let phase: HandsFreeState.Phase
    var muted = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: phase == .stopped || muted)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let pulse = 0.55 + 0.45 * (0.5 + 0.5 * sin(t * 2 * .pi / 1.6))
            let lit: Double = switch phase {
            case .working, .warmingUp: pulse
            case .stopped: 0.25
            default: 1
            }
            let brightness = muted && phase == .listening ? 0.22 : lit
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .opacity(brightness)
                .shadow(color: color.opacity(0.9 * brightness), radius: 4)
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch phase {
        case .listening: Theme.pink
        case .working, .warmingUp: Theme.gold
        case .speaking: Color(red: 0.55, green: 0.47, blue: 1.0)
        case .stopped: .white
        }
    }
}

/// The turn's running time, like a tape counter.
private struct TurnClock: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { timeline in
            let seconds = max(0, Int(timeline.date.timeIntervalSince(since)))
            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.42))
                .contentTransition(.numericText(countsDown: false))
                .animation(.snappy(duration: 0.3), value: seconds)
        }
        .accessibilityLabel("Working for")
    }
}

@MainActor
extension VoiceSession {
    /// The session, as hands-free mode shows it (tap voice mode, and a "Hey Selector" request).
    var handsFreeState: HandsFreeState {
        var state = HandsFreeState()
        switch phase {
        case .preparing(let fraction):
            state.phase = .warmingUp
            state.label = "Warming up"
            state.counter = fraction.map { "\(Int($0 * 100))%" }
        case .listening:
            state.phase = .listening
            state.label = muted ? "Microphone off" : "Listening"
        case .transcribing:
            state.phase = .working
            state.label = "Heard"
        case .thinking:
            state.phase = .working
            state.label = stage?.label ?? "Thinking"
            state.counter = stage?.counter
        case .speaking:
            state.phase = .speaking
            state.label = "Speaking"
        case .failed(let message):
            state.phase = .stopped
            state.label = "Stopped"
            state.notice = message
        }
        state.startedAt = turnStartedAt
        state.readout = readout
        if phase == .listening, !liveWords.isEmpty {
            // Talking again: their words take over from the last reply.
            state.userWords = liveWords
        } else {
            state.userWords = heard
            state.selectorWords = reply
        }
        if let problem = voiceProblem { state.notice = problem }
        state.muted = muted
        return state
    }
}

/// Hands-free sizes, shared with home so its card is the same card: as wide as the composer
/// (16 pt from each edge), the square meter inside it with 20 pt all round. On short screens
/// the meter gives way first, so the controls always fit.
enum HandsFreeLayout {
    /// `reserve` is the height everything else needs below the meter.
    static func meterSide(in size: CGSize, reserve: CGFloat = 440) -> CGFloat {
        let byWidth = min(size.width, 712) - 32 - 40
        let byHeight = size.height - reserve
        return max(140, min(byWidth, byHeight))
    }

    static func cardWidth(in size: CGSize) -> CGFloat { meterSide(in: size) + 40 }
}
