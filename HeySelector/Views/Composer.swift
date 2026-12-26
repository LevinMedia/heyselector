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
            // The glass sits behind the content as its own layer. Applied to the content itself, it
            // takes the text field in with it, and on iOS 27 the typed text and placeholder vanish.
            content.background {
                Color.clear.glassEffect(.regular, in: shape)
            }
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
    @Environment(WakeWordController.self) private var wake: WakeWordController?
    private var voiceLive: Bool { wake?.voiceLive ?? false }

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var expanded: Bool { focused || hasText }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The field stays in the same spot in both states so it keeps focus.
            HStack(spacing: 8) {
                // Colours set outright: on iOS 26's glass the field otherwise drew its text dark on dark.
                TextField(text: $text, prompt: Text(voiceLive ? "" : placeholder).foregroundStyle(.white.opacity(0.45)),
                          axis: .vertical) {
                    Text(placeholder)
                }
                    // While voice is live, the empty field says so instead of "Ask HeySelector".
                    .overlay(alignment: .leading) {
                        if voiceLive && text.isEmpty && !focused {
                            ListeningTicker().allowsHitTesting(false)
                        }
                    }
                    .foregroundStyle(.white)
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
        .modifier(ListeningAura(cornerRadius: expanded ? 26 : 29))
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
            VoiceControls {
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

/// The composer's voice controls. Normally the pink button opens voice mode. While voice is live
/// (after a hand-off), an X to its left leaves voice, and the pink button returns to the now-playing view.
private struct VoiceControls: View {
    var onVoice: () -> Void
    @Environment(WakeWordController.self) private var wake: WakeWordController?

    var body: some View {
        if let wake, wake.voiceLive {
            HStack(spacing: 8) {
                Button { wake.endVoiceLive() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .frame(width: 42, height: 42)
                        .background(Color(white: 0.2), in: Circle())
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("End voice")
                // Talk now, like saying "Hey Selector", wherever you are.
                VoiceButton { wake.talkNow() }
                    .accessibilityLabel("Talk now")
            }
            .transition(.opacity)
        } else {
            VoiceButton(action: onVoice)
        }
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
    @Environment(WakeWordController.self) private var wake: WakeWordController?

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                Group {
                    if wake?.voiceLive ?? false {
                        ListeningTicker()
                    } else {
                        Text(placeholder)
                            .font(.system(size: 17))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Open conversation")
            VoiceControls(onVoice: onVoice)
        }
        .padding(.leading, 20)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .frame(minHeight: 58)
        .buttonStyle(.plain)
        .modifier(ComposerSurface(cornerRadius: 29))
        .modifier(ListeningAura(cornerRadius: 29))
    }
}

/// A glow around the composer while "Hey Selector" is listening: it breathes while standing by
/// and brightens once it hears the wake phrase, so the input box is visibly where voice lives.
private struct ListeningAura: ViewModifier {
    var cornerRadius: CGFloat
    @Environment(WakeWordController.self) private var wake: WakeWordController?

    func body(content: Content) -> some View {
        let active = wake?.isActive ?? false
        let heard = wake?.session?.handedToSelector ?? false
        content
            .background {
                if active { AuraRing(cornerRadius: cornerRadius, heard: heard, beat: wake?.beat ?? 0, glow: true).transition(.opacity) }
            }
            .overlay {
                if active { AuraRing(cornerRadius: cornerRadius, heard: heard, beat: wake?.beat ?? 0, glow: false).transition(.opacity) }
            }
            .animation(.easeInOut(duration: 0.5), value: active)
            .accessibilityHint(active ? "Listening for \u{201C}Hey Selector\u{201D}" : "")
    }
}

private struct AuraRing: View {
    var cornerRadius: CGFloat
    var heard: Bool
    /// The music's pulse as the mic hears it, 0...1.
    var beat: Double
    /// The soft outer glow (behind the composer) or the crisp ring on its edge.
    var glow: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            // One slow breath every 2.6 s; the colours drift round once every 9 s.
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 2.6)
            let colors = AngularGradient(colors: [Theme.violet, Theme.pink, Theme.gold, Theme.pink, Theme.violet],
                                         center: .center, angle: .degrees(t * 40))
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            if glow {
                shape.stroke(colors, lineWidth: heard ? 10 : 7 + 6 * beat)
                    .blur(radius: heard ? 18 : 14)
                    .opacity(heard ? 0.95 : 0.25 + 0.25 * breath + 0.5 * beat)
            } else {
                shape.strokeBorder(colors, lineWidth: 1.5)
                    .opacity(heard ? 1 : 0.45 + 0.25 * breath + 0.3 * beat)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
    /// "Hey Selector" standby hands over the mic while voice mode is open.
    @Environment(WakeWordController.self) private var wake: WakeWordController?

    init(context: String, respond: @escaping (String, @escaping (VoiceUpdate) -> Void) async -> VoiceTurn,
         onKeyboard: @escaping () -> Void) {
        self.context = context
        self.onKeyboard = onKeyboard
        _session = State(initialValue: VoiceSession(respond: respond))
    }

    var body: some View {
        HandsFreeView(state: state, spectrum: { session.spectrum() }, onTapMeter: { session.interrupt() },
                      onToggleMute: { session.toggleMute() },
                      onType: {
                          session.stop()
                          close(then: onKeyboard)
                      },
                      onEnd: {
                          session.stop()
                          close()
                      })
        // In and out by a dip: up from black when it opens, down to black before it goes.
        .opacity(shown && !(wake?.voiceDipping ?? false) ? 1 : 0)
        .animation(.easeInOut(duration: 0.3), value: wake?.voiceDipping ?? false)
        .background(Color.black.ignoresSafeArea())
        .onAppear { withAnimation(.easeOut(duration: 0.32).delay(0.05)) { shown = true } }
        .onAppear { wake?.tapVoiceOpened() }
        .task { await session.start() }
        .onDisappear {
            session.stop()
            // Standby can have the mic back once the closing chime has rung out.
            Task { @MainActor in
                await session.released()
                wake?.tapVoiceClosed()
            }
        }
        // A turn that hands off (playing a new crate), or a long silence, closes voice.
        .onChange(of: session.isOver) { _, done in
            // A hand-off has already swapped this screen for the now-playing view.
            if done && wake?.voiceRequest != nil && !(wake?.voiceDipping ?? false) { close() }
        }
    }

    @State private var shown = false

    /// Dips to black, then goes; the screen underneath fades back up.
    private func close(then after: @escaping () -> Void = {}) {
        withAnimation(.easeIn(duration: 0.24)) { shown = false } completion: {
            if let wake { wake.closeVoiceMode() } else { dismiss() }
            after()
        }
    }

    private var state: HandsFreeState { session.handsFreeState }
}

/// The composer's placeholder while voice is live: a dot that pulses with the music and
/// "Listening", taking turns with things to try saying, shuffled, forever.
struct ListeningTicker: View {
    @Environment(WakeWordController.self) private var wake: WakeWordController?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingPrompt = false
    @State private var prompt = ""
    @State private var bag: [String] = []

    private static let prompts = [
        "Hey Selector, skip this one", "Hey Selector, start this over", "Hey Selector, something darker",
        "Hey Selector, play the last track", "Hey Selector, more like this", "Hey Selector, slow it down",
        "Hey Selector, next", "Hey Selector, something to dance to",
    ]

    var body: some View {
        let listening = wake?.isActive ?? false
        ZStack(alignment: .leading) {
            if showingPrompt && listening {
                Text("\u{201C}\(prompt)\u{201D}")
                    .foregroundStyle(.white.opacity(0.42))
                    .id(prompt)
                    .transition(reduceMotion ? .opacity : .push(from: .bottom))
            } else {
                HStack(spacing: 9) {
                    Circle()
                        .fill(Theme.pink)
                        .frame(width: 7, height: 7)
                        .scaleEffect(1 + (wake?.beat ?? 0) * 0.5)
                        .opacity(listening ? 1 : 0.35)
                        .shadow(color: Theme.pink.opacity(listening ? 0.8 : 0), radius: 4)
                        .animation(.easeOut(duration: 0.12), value: wake?.beat ?? 0)
                    Text(listening ? "Listening" : "Starting voice\u{2026}")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .transition(reduceMotion ? .opacity : .push(from: .bottom))
            }
        }
        .font(.system(size: 17))
        .lineLimit(1)
        // Clip the lines rolling past, with room at the sides for the dot's glow.
        .padding(.horizontal, 8)
        .clipped()
        .padding(.horizontal, -8)
        .animation(.smooth(duration: 0.45), value: showingPrompt)
        .animation(.smooth(duration: 0.45), value: prompt)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3.2))
                if bag.isEmpty { bag = Self.prompts.shuffled() }
                prompt = bag.removeLast()
                showingPrompt = true
                try? await Task.sleep(for: .seconds(3.6))
                showingPrompt = false
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(listening ? "Listening for Hey Selector" : "Starting voice")
    }
}
