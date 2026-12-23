import SwiftUI

/// Reading text for the conversation: full-width body copy with generous leading.
struct Prose: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 17))
            .lineSpacing(6)
            .foregroundStyle(.white.opacity(0.94))
    }
}

/// Types the selector's words out letter by letter, like a live reply, instead of showing
/// them all at once. With `animate` off (older messages) it shows everything immediately.
struct StreamingText: View {
    let text: String
    var animate = true
    var onFinish: () -> Void = {}

    @State private var shown = 0


    var body: some View {
        // The full text sits hidden underneath so the layout doesn't jump as words arrive.
        Text(text)
            .modifier(Prose())
            .hidden()
            .overlay(alignment: .topLeading) {
                Text(text.prefix(shown)).modifier(Prose())
            }
            .task {
                guard animate else { shown = text.count; onFinish(); return }
                // A few letters per tick keeps long replies to a few seconds.
                while shown < text.count {
                    try? await Task.sleep(for: .milliseconds(16))
                    shown = min(shown + 3, text.count)
                }
                onFinish()
            }
    }
}

/// The composer's surface: Liquid Glass on iOS 26 (like ChatGPT's input), a frosted material before that.
private struct ComposerSurface: ViewModifier {
    var cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(.white.opacity(0.1)))
        }
    }
}

/// The one way to talk to HeySelector. At rest it's a single-line pill; while typing it
/// grows into a card with the text on top and the action below, like ChatGPT.
/// Empty, the action is the mic (voice first); with text, it's send.
struct Composer: View {
    @Binding var text: String
    var placeholder: String
    var isBusy = false
    var autofocus = false
    var onSend: () -> Void
    var onVoice: () -> Void
    /// Tells the screen when typing starts and stops, so it can move the composer.
    var onFocusChange: (Bool) -> Void = { _ in }

    @FocusState private var focused: Bool

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var expanded: Bool { focused || hasText }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The field stays in the same spot in both states so it keeps focus.
            HStack(spacing: 8) {
                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .font(.system(size: 17))
                    .tint(Theme.gold)
                if !expanded { action }
            }
            if expanded {
                HStack {
                    Spacer()
                    action
                }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, expanded ? 10 : 7)
        .padding(.top, expanded ? 16 : 7)
        .padding(.bottom, expanded ? 10 : 7)
        .frame(minHeight: 58)
        .buttonStyle(.plain)
        .modifier(ComposerSurface(cornerRadius: expanded ? 26 : 29))
        .animation(.snappy(duration: 0.22), value: expanded)
        .animation(.snappy(duration: 0.2), value: hasText)
        .onAppear { if autofocus { focused = true } }
        .onChange(of: focused) { onFocusChange(focused) }
    }

    @ViewBuilder
    private var action: some View {
        if isBusy {
            ProgressView()
                .tint(.white)
                .frame(width: 42, height: 42)
        } else if hasText {
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 17, weight: .bold))
                    .frame(width: 42, height: 42)
                    .background(.white, in: Circle())
                    .foregroundStyle(.black)
            }
            .accessibilityLabel("Send")
        } else {
            VoiceButton {
                focused = false
                onVoice()
            }
        }
    }

    private func send() {
        guard hasText, !isBusy else { return }
        focused = false
        onSend()
    }
}

private struct VoiceButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "waveform")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 42, height: 42)
                .background(Theme.pink, in: Circle())
                .foregroundStyle(.white)
        }
        .accessibilityLabel("Talk to HeySelector")
    }
}

/// Looks like the composer at rest but opens the conversation sheet instead of typing in place.
struct ChatLauncher: View {
    var placeholder: String
    var onOpen: () -> Void
    var onVoice: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                Text(placeholder)
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Open conversation")
            VoiceButton(action: onVoice)
        }
        .padding(.leading, 20)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .frame(minHeight: 58)
        .buttonStyle(.plain)
        .modifier(ComposerSurface(cornerRadius: 29))
    }
}

/// Tappable source chips. OpenAI requires web-search citations to be visible and clickable.
struct SourceLinks: View {
    let sources: [Source]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Sources")
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .kerning(1)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(sources) { source in
                        if let link = source.link {
                            Link(destination: link) {
                                Label(source.label, systemImage: "link")
                                    .font(.caption)
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .frame(height: 30)
                                    .background(.white.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            // Run the chips edge to edge so they slide off the screen, not off the text column.
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .padding(.horizontal, -20)
        }
    }
}

/// Voice mode: a full-screen, hands-free conversation. It listens, transcribes on-device,
/// answers out loud, and listens again until the user ends it. Talk over a reply to cut in.
struct VoiceModeView: View {
    var context: String
    var onKeyboard: () -> Void
    @State private var session: VoiceSession
    @Environment(\.dismiss) private var dismiss

    init(context: String, respond: @escaping (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn,
         onKeyboard: @escaping () -> Void) {
        self.context = context
        self.onKeyboard = onKeyboard
        _session = State(initialValue: VoiceSession(respond: respond))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 28) {
                Text(context)
                    .font(.footnote.weight(.semibold))
                    .textCase(.uppercase)
                    .kerning(1.5)
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.top, 24)
                Spacer()
                orb
                    .onTapGesture { session.interrupt() }
                VStack(spacing: 12) {
                    Text(status).font(.title2.weight(.semibold))
                    if !session.heard.isEmpty {
                        Text("\u{201C}\(session.heard)\u{201D}")
                            .font(.body)
                            .foregroundStyle(.white.opacity(0.6))
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }
                    // The voice couldn't speak (no fallback to another voice): show the reply instead.
                    if let problem = session.voiceProblem {
                        if !session.reply.isEmpty {
                            Text(session.reply)
                                .font(.body)
                                .multilineTextAlignment(.center)
                                .lineLimit(6)
                        }
                        Label(problem, systemImage: "speaker.slash")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    }
                    if case .failed(let message) = session.phase {
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.6))
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(minHeight: 120, alignment: .top)
                Spacer()
                HStack(spacing: 40) {
                    VoiceControl(systemName: "keyboard", label: "Type instead") {
                        session.stop()
                        dismiss()
                        onKeyboard()
                    }
                    VoiceControl(systemName: "xmark", label: "End voice", prominent: true) {
                        session.stop()
                        dismiss()
                    }
                }
                .padding(.bottom, 24)
            }
            .padding(.horizontal, 24)
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .task { await session.start() }
        .onDisappear { session.stop() }
        // A turn that hands off (playing a new crate), or a long silence, closes voice.
        .onChange(of: session.isOver) { _, done in
            if done { dismiss() }
        }
    }

    private var status: String {
        switch session.phase {
        case .preparing(let fraction?): "Getting voice ready… \(Int(fraction * 100))%"
        case .preparing: "Getting voice ready…"
        case .listening: "Listening…"
        case .transcribing: "Got it…"
        case .thinking: "Thinking…"
        case .speaking: "Speaking"
        case .failed: "Voice stopped"
        }
    }

    private var orb: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let scale: Double = switch session.phase {
            case .listening: 1 + session.level * 0.35 + 0.02 * sin(t * 2)
            case .speaking: 1 + 0.07 * sin(t * 7) + 0.04 * sin(t * 11.3)
            case .thinking, .transcribing: 1 + 0.05 * sin(t * 3)
            default: 0.9 + 0.02 * sin(t * 1.5)
            }
            Circle()
                .fill(Theme.pink)
                .frame(width: 180, height: 180)
                .scaleEffect(scale)
                .opacity(session.phase == .listening || session.phase == .speaking ? 1 : 0.6)
                .shadow(color: Theme.pink.opacity(0.6), radius: 40)
                .animation(.easeOut(duration: 0.12), value: session.level)
        }
        .accessibilityLabel(status)
        .accessibilityHint("Tap to skip the reply or finish talking")
    }
}

private struct VoiceControl: View {
    let systemName: String
    let label: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 64, height: 64)
                .background(prominent ? Color.white : Color(white: 0.16), in: Circle())
                .foregroundStyle(prominent ? .black : .white)
        }
        .accessibilityLabel(label)
    }
}
