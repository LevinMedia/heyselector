import SwiftUI

/// The turn in progress: the selector's read on the request as it's written, then one line of
/// progress (searching, picking, finding songs). Once the turn is saved, the thread shows it instead.
struct LiveTurn: View {
    let generator: PlaylistGenerator

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !generator.understanding.isEmpty {
                Text(generator.understanding)
                    .modifier(Prose())
                    .animation(.default, value: generator.understanding)
            }
            if generator.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    StatusTicker(title: generator.statusTitle, stepKey: generator.stage.rawValue)
                    StatusDetail(lines: generator.statusDetail)
                        .padding(.leading, 30)
                }
            }
            if let error = generator.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text(error).foregroundStyle(.red)
                    if error.contains("usage limit") {
                        Link("Manage usage", destination: ChatGPTAuth.usageURL)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// After the work is done: "Worked for 35s ›", which expands into a quiet timeline of what
/// the selector did: its searches, its picks, and anything it left out.
struct WorkLogView: View {
    let log: WorkLog
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(duration: 0.35)) { expanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Text("Worked for \(Self.duration(log.seconds))")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    let queries = log.searches.map(Self.clean).filter { !$0.isEmpty }
                    TimelineStep(title: queries.isEmpty ? "Drew on what it knows" : "Searched the web",
                                 isLast: false) {
                        if !queries.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(queries, id: \.self) { QueryChip(text: $0) }
                            }
                        }
                    }
                    TimelineStep(title: "Picked the tracks", isLast: log.leftOut.isEmpty) {
                        Text("\(log.picked) picked · \(log.found) found in Apple Music")
                            .monospacedDigit()
                    }
                    if !log.leftOut.isEmpty {
                        TimelineStep(title: "Left out", isLast: true) {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(log.leftOut, id: \.self) { Text($0).lineLimit(1) }
                                Text("Not on Apple Music")
                                    .foregroundStyle(.white.opacity(0.3))
                            }
                        }
                    }
                }
                .padding(.top, 14)
                .transition(.opacity.combined(with: .offset(y: -6)))
            }
        }
    }

    static func duration(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        return total < 60 ? "\(total)s" : "\(total / 60)m \(total % 60)s"
    }

    /// Search engine syntax (site:, quotes, operators) reads as noise; keep the words.
    static func clean(_ query: String) -> String {
        query
            .split(separator: " ")
            .filter { !$0.contains(":") && $0 != "OR" && $0 != "AND" }
            .joined(separator: " ")
            .replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}

/// One step on the timeline: a dot on a hairline rail, a short title, and quieter detail.
private struct TimelineStep<Detail: View>: View {
    let title: String
    let isLast: Bool
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                Circle()
                    .fill(.white.opacity(0.55))
                    .frame(width: 6, height: 6)
                    .padding(.top, 6)
                if !isLast {
                    Rectangle()
                        .fill(.white.opacity(0.12))
                        .frame(width: 1)
                        .padding(.top, 4)
                }
            }
            .frame(width: 6)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                detail()
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(.bottom, isLast ? 0 : 16)
        }
        .padding(.leading, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct QueryChip: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 10, weight: .semibold))
            Text(text).lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.white.opacity(0.06), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.08)))
    }
}

/// A single status line under the selector's reply. When a step finishes it shows a check
/// for a beat, then the next step pushes it out with its own spinner.
private struct StatusTicker: View {
    let title: String
    /// Changes when the step changes (not when its counter ticks).
    let stepKey: Int

    @State private var shown: (title: String, done: Bool, key: Int)?

    var body: some View {
        let line = shown ?? (title, false, stepKey)
        HStack(spacing: 10) {
            Group {
                if line.done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.gold)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 20)
            Text(line.done ? line.title : title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .contentTransition(.numericText())
        }
        .id(line.key * 2 + (line.done ? 1 : 0))
        .transition(.push(from: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .combine)
        .onChange(of: stepKey) { oldKey, newKey in
            let finished = shown?.title ?? title
            withAnimation(.snappy) { shown = (finished, true, oldKey) }
            Task {
                try? await Task.sleep(for: .milliseconds(700))
                withAnimation(.snappy) { shown = (title, false, newKey) }
                shown = nil
            }
        }
        .onChange(of: title) { _, newTitle in
            if let current = shown, !current.done { shown = (newTitle, false, current.key) }
        }
    }
}

/// The lines under the step: the latest searches, picks, or Apple Music matches, newest at the
/// bottom and brightest, older ones fading up and away.
struct StatusDetail: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.element) { index, line in
                Text(line)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(index == lines.count - 1 ? 0.62 : 0.32))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .transition(.asymmetric(insertion: .push(from: .bottom).combined(with: .opacity),
                                            removal: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: lines)
        .accessibilityElement(children: .combine)
    }
}
