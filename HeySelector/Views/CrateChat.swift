import Foundation
import Observation
import SwiftData
import SwiftUI

/// A conversation scoped to one crate. Each turn sends the crate's tracklist plus the recent
/// thread (the ChatGPT plan route keeps no history server-side). Kept in memory for now.
@MainActor
@Observable
final class CrateChat {
    struct Message: Identifiable {
        enum Role { case user, selector }
        let id = UUID()
        let role: Role
        let text: String
        var sources: [Source] = []
        /// The collapsible record of what the selector did to make the crate.
        var workLog: WorkLog?
        /// A crate this reply made, shown with a Play button.
        var crate: Playlist?
        /// New replies type themselves on; the seeded history appears at once.
        var animate = false
    }

    private(set) var messages: [Message] = []
    private(set) var isThinking = false

    /// Starts the thread where creating the crate left off: the request, the selector's
    /// read on it, and its commentary on the picks (with sources).
    func seed(from playlist: Playlist) {
        guard messages.isEmpty else { return }
        if !playlist.originalPrompt.isEmpty { messages.append(Message(role: .user, text: playlist.originalPrompt)) }
        if !playlist.understanding.isEmpty { messages.append(Message(role: .selector, text: playlist.understanding)) }
        if let log = playlist.workLog { messages.append(Message(role: .selector, text: "", workLog: log)) }
        if !playlist.selectorMessage.isEmpty {
            messages.append(Message(role: .selector, text: playlist.selectorMessage, sources: playlist.sources))
        }
    }

    func send(_ text: String, playlist: Playlist, auth: ChatGPTAuth, music: MusicService, context: ModelContext) async {
        messages.append(Message(role: .user, text: text))
        isThinking = true
        defer { isThinking = false }
        do {
            if auth.selectedModel == nil { await auth.loadModels() }
            guard let model = auth.selectedModel else { throw AppError("No ChatGPT model is available.") }
            let input = messages.suffix(12).map { message -> [String: Any] in
                ["role": message.role == .user ? "user" : "assistant", "content": message.text]
            }
            let (output, _) = try await ResponsesClient(auth: auth).createWithWebSearch(
                model: model,
                instructions: Self.instructions(for: playlist),
                input: input,
                tools: [Self.updateCrateTool, SelectorPrompt.createPlaylistTool]
            )
            var reply = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var sources = output.citations
            var made: Playlist?
            if let call = output.calls.first(where: { $0.name == "update_crate" }) {
                let edit = try JSONDecoder().decode(Edit.self, from: Data(call.arguments.utf8))
                await apply(edit, to: playlist, music: music, context: context)
                reply = edit.message
            } else if let call = output.calls.first(where: { $0.name == "create_playlist" }) {
                let proposal = try JSONDecoder().decode(SelectorPrompt.Proposal.self, from: Data(call.arguments.utf8))
                made = await create(proposal, request: text, music: music, context: context)
                reply = proposal.message
                sources += proposal.sources.compactMap { Source(title: $0.title, url: $0.url) }
            }
            messages.append(Message(role: .selector,
                                    text: reply.isEmpty ? "Hmm, I lost the thread. Say that again?" : reply,
                                    sources: sources, crate: made, animate: true))
        } catch {
            messages.append(Message(role: .selector, text: error.localizedDescription))
        }
    }

    /// The crate's new tracklist, in order. Songs already in the crate keep their match.
    private struct Edit: Decodable {
        let name: String
        let message: String
        let tracks: [SelectorPrompt.Proposal.Track]
    }

    private func apply(_ edit: Edit, to playlist: Playlist, music: MusicService, context: ModelContext) async {
        var existing = playlist.orderedEntries
        var added: [PlaylistEntry] = []
        for (index, track) in edit.tracks.enumerated() {
            let key = MusicService.normalize(track.artist) + "|" + MusicService.normalize(track.title)
            if let i = existing.firstIndex(where: { entry in
                [entry.artist + "|" + entry.title, (entry.matchedArtist ?? "") + "|" + (entry.matchedTitle ?? "")]
                    .contains { part in
                        let bits = part.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                        return MusicService.normalize(bits[0]) + "|" + MusicService.normalize(bits[1]) == key
                    }
            }) {
                existing.remove(at: i).position = index
            } else {
                let entry = PlaylistEntry(position: index, artist: track.artist, title: track.title,
                                          versionNote: track.version_note)
                entry.origin = "chat"
                if (40...250).contains(track.bpm) { entry.bpm = track.bpm }
                entry.energy = min(max(track.energy, 0), 1)
                context.insert(entry)
                entry.playlist = playlist
                added.append(entry)
            }
        }
        for leftover in existing { context.delete(leftover) }
        let name = edit.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { playlist.name = name }
        try? context.save()
        await music.resolve(added)
        playlist.removeNotFound(in: context)
        playlist.updatedAt = Date()
        try? context.save()
    }

    private func create(_ proposal: SelectorPrompt.Proposal, request: String, music: MusicService,
                        context: ModelContext) async -> Playlist {
        let crate = Playlist(name: proposal.name, summary: proposal.description,
                             originalPrompt: request, selectorMessage: proposal.message)
        crate.sources = proposal.sources.compactMap { Source(title: $0.title, url: $0.url) }
        context.insert(crate)
        for (index, track) in proposal.tracks.enumerated() {
            let entry = PlaylistEntry(position: index, artist: track.artist, title: track.title,
                                      versionNote: track.version_note)
            if (40...250).contains(track.bpm) { entry.bpm = track.bpm }
            entry.energy = min(max(track.energy, 0), 1)
            context.insert(entry)
            entry.playlist = crate
        }
        try? context.save()
        await music.resolve(crate.orderedEntries)
        crate.removeNotFound(in: context)
        try? context.save()
        return crate
    }

    private static let updateCrateTool: [String: Any] = [
        "type": "function",
        "name": "update_crate",
        "description": "Change this crate: add, remove, replace, or reorder songs, or rename it. Give the complete new tracklist in order.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["name", "message", "tracks"],
            "properties": [
                "name": ["type": "string", "description": "The crate's name; repeat the current one unless renaming."],
                "message": ["type": "string", "description": "One or two casual sentences on what you changed and why."],
                // Same track shape as creating a crate.
                "tracks": ((SelectorPrompt.createPlaylistTool["parameters"] as? [String: Any])?["properties"]
                    as? [String: Any])?["tracks"] ?? [:],
            ],
        ],
    ]

    private static func instructions(for playlist: Playlist) -> String {
        let tracks = playlist.orderedEntries.enumerated().map { index, entry in
            "\(index + 1). \(entry.matchedArtist ?? entry.artist) — \(entry.matchedTitle ?? entry.title)"
        }.joined(separator: "\n")
        return """
        You are HeySelector, a music companion who knows records deeply. The user is the selector; \
        you're the friend at their side. You're talking about one crate they made:

        Crate: \(playlist.name)
        Original request: \(playlist.originalPrompt)
        Tracks:
        \(tracks)

        Answer like a knowledgeable friend: specific, warm, brief (two to four sentences unless asked \
        for more). Explain why songs fit, suggest what could come next, talk sequencing and history. \
        Never quote lyrics. Use web search for facts you're unsure of, popularity or stream counts, \
        and recent releases.

        When the user wants this crate changed (add, remove, swap, reorder, rename, extend), call \
        update_crate with the full new tracklist in order, keeping songs they didn't mention exactly \
        as listed. When they want a different, new crate, call create_playlist (about 20 tracks unless \
        asked). Only real, released recordings likely to be on Apple Music; never invent a song.
        """
    }
}

/// The crate conversation, shown as a sheet over the crate so the tracklist stays visible.
struct CrateChatSheet: View {
    let playlist: Playlist
    let chat: CrateChat
    var onVoice: () -> Void

    @Environment(ChatGPTAuth.self) private var auth
    @Environment(MusicService.self) private var music
    @Environment(\.modelContext) private var context
    @State private var text = ""
    @State private var focused = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(playlist.name).font(.headline).lineLimit(1)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(Color(white: 0.14), in: Circle())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(chat.messages) { message in
                            Bubble(message: message).id(message.id)
                        }
                        if chat.isThinking {
                            Label("Thinking…", systemImage: "opticaldisc")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .id("thinking")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                // Keep the latest reply pinned just above the composer: on open, on new
                // messages, and when the keyboard comes up.
                .defaultScrollAnchor(.bottom)
                .onChange(of: chat.messages.count) { pinToBottom(proxy) }
                .onChange(of: focused) { pinToBottom(proxy) }
                .onAppear { pinToBottom(proxy, animated: false) }
            }

            Composer(text: $text, placeholder: "Ask HeySelector", isBusy: chat.isThinking,
                     autofocus: true, onSend: send, onVoice: onVoice,
                     onFocusChange: { focused = $0 })
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func pinToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        let bottom: AnyHashable
        if !chat.isThinking, let last = chat.messages.last { bottom = last.id } else { bottom = "thinking" }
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
        guard !message.isEmpty else { return }
        text = ""
        Task { await chat.send(message, playlist: playlist, auth: auth, music: music, context: context) }
    }
}

private struct Bubble: View {
    let message: CrateChat.Message

    @Environment(MusicService.self) private var music
    @Environment(\.openCrate) private var openCrate
    @Environment(\.dismiss) private var dismiss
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
            // The selector writes full width, no bubble, like ChatGPT.
            VStack(alignment: .leading, spacing: 14) {
                if let log = message.workLog { WorkLogView(log: log) }
                if !message.text.isEmpty {
                    StreamingText(text: message.text, animate: message.animate) {
                        withAnimation(.easeOut(duration: 0.25)) { finished = true }
                    }
                }
                // Sources and Play land once the words have finished typing.
                if finished || message.text.isEmpty {
                    if !message.sources.isEmpty { SourceLinks(sources: message.sources) }
                    if let crate = message.crate { play(crate) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The new crate's name and one action: start it and go to it.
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
                dismiss()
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
    /// Navigates to a crate from anywhere below home (set by HomeView).
    @Entry var openCrate: (Playlist) -> Void = { _ in }
}
