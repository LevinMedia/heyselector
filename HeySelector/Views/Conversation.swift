import SwiftData
import SwiftUI

/// A saved conversation with the selector: every message so far, the turn in progress, and the
/// composer. Used for home chats and for each crate's chat; typed and spoken turns land here alike.
struct ConversationView: View {
    var title: String
    /// Nil until the first message of a new chat.
    let thread: ChatThread?
    let generator: PlaylistGenerator
    var emptyHint: String?
    var autofocus = false
    var onClose: (() -> Void)?
    var onSend: (String) -> Void
    var onVoice: () -> Void

    @State private var text = ""
    @State private var focused = false

    private var messages: [ChatMessage] { thread?.orderedMessages ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline).lineLimit(1)
                Spacer()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .background(Color(white: 0.14), in: Circle())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, onClose == nil ? 20 : 8)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if messages.isEmpty && generator.request == nil, let emptyHint {
                            Text(emptyHint).foregroundStyle(.secondary)
                        }
                        ForEach(messages) { message in
                            ChatBubble(message: message, animate: generator.fresh.contains(message.id))
                                .id(message.id)
                        }
                        if generator.isRunning || generator.error != nil {
                            LiveTurn(generator: generator).id("live")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                // Keep the latest reply pinned just above the composer: on open, on new
                // messages, while the selector works, and when the keyboard comes up.
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.count) { pinToBottom(proxy) }
                .onChange(of: generator.isRunning) { pinToBottom(proxy) }
                .onChange(of: generator.understanding) { pinToBottom(proxy, animated: false) }
                .onChange(of: focused) { pinToBottom(proxy) }
                .onAppear { pinToBottom(proxy, animated: false) }
            }

            Composer(text: $text, placeholder: "Ask HeySelector", isBusy: generator.isBusy,
                     autofocus: autofocus, onSend: send, onVoice: onVoice,
                     onFocusChange: { focused = $0 })
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
    }

    private func pinToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        let bottom: AnyHashable
        if generator.isRunning || generator.error != nil {
            bottom = "live"
        } else if let last = messages.last {
            bottom = last.id
        } else {
            return
        }
        // Wait a beat so the keyboard has resized the scroll view before scrolling.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if animated {
                withAnimation(.snappy(duration: 0.3)) { proxy.scrollTo(bottom, anchor: .bottom) }
            } else {
                proxy.scrollTo(bottom, anchor: .bottom)
            }
        }
    }

    private func send() {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !generator.isBusy else { return }
        text = ""
        onSend(message)
    }
}

/// One saved message. The user's sit in a bubble on the right; the selector writes full width,
/// like ChatGPT, with its work log, sources, and a Play button for a crate it made.
struct ChatBubble: View {
    let message: ChatMessage
    /// New replies type themselves on; saved history appears at once.
    var animate = false

    @Environment(MusicService.self) private var music
    @Environment(\.modelContext) private var context
    @Environment(\.openCrate) private var openCrate
    @State private var finished = false

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 56)
                Text(message.text)
                    .font(.system(size: 17))
                    .lineSpacing(4)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                if let log = message.workLog { WorkLogView(log: log) }
                if !message.text.isEmpty {
                    StreamingText(text: message.text, animate: animate) {
                        withAnimation(.easeOut(duration: 0.25)) { finished = true }
                    }
                }
                // Sources and Play land once the words have finished typing.
                if finished || message.text.isEmpty {
                    if !message.sources.isEmpty { SourceLinks(sources: message.sources) }
                    if let id = message.crateID, let crate = context.playlist(id) { play(crate) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The crate's name and one action: start it and go to it.
    private func play(_ crate: Playlist) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(crate.name).font(.headline)
                Text("\(crate.orderedEntries.count) songs")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                Task { await music.play(crate.orderedEntries) }
                openCrate(crate)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.white)
            .foregroundStyle(.black)
        }
    }
}

extension EnvironmentValues {
    /// Closes the conversation and navigates to a crate (set by HomeView).
    @Entry var openCrate: (Playlist) -> Void = { _ in }
}
