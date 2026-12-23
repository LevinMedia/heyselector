import MusicKit
import SwiftUI

/// A local playlist: the selector's note, the tracklist with match status, and Play.
/// (The prototype's visualizer lives in Visualizer/ and is set aside for now.)
struct PlaylistView: View {
    let playlist: Playlist

    @Environment(MusicService.self) private var music
    @Environment(\.modelContext) private var context
    @State private var isRetrying = false
    @State private var generator = PlaylistGenerator()
    @State private var thread: ChatThread?
    @State private var showChat = false
    @State private var showVoice = false
    @Environment(ChatGPTAuth.self) private var auth
    @Environment(\.openCrate) private var openCrate

    private var entries: [PlaylistEntry] { playlist.orderedEntries }

    /// This crate's saved conversation.
    private var crateThread: ChatThread {
        thread ?? ChatThread.forCrate(playlist, in: context)
    }

    private func send(_ text: String) {
        let thread = crateThread
        Task {
            await generator.send(text, in: thread, focus: playlist, auth: auth, music: music, context: context)
        }
    }

    /// Talking about this crate goes through its chat, so the thread keeps what was said.
    private func voiceTurn(_ heard: String, update: @escaping (VoiceUpdate) -> Void) async -> VoiceTurn {
        guard let outcome = await generator.send(heard, in: crateThread, focus: playlist, auth: auth,
                                                 music: music, context: context, onVoice: update) else {
            return VoiceTurn(say: generator.error ?? "Sorry, I missed that.")
        }
        guard let made = outcome.made else { return VoiceTurn(say: outcome.reply) }
        return VoiceTurn(say: VoiceTurn.announce(made)) {
            openCrate(made)
            Task { await music.play(made.orderedEntries) }
        }
    }
    private var matchedCount: Int { entries.filter { $0.resolution == .matched }.count }
    private var unmatched: [PlaylistEntry] { entries.filter { $0.resolution != .matched } }
    private var totalMinutes: Int { Int(entries.compactMap(\.durationSeconds).reduce(0, +) / 60) }
    private var currentID: String? { music.currentItemID }

    var body: some View {
        ZStack {
            Theme.background
            ScrollViewReader { proxy in
            List {
                Section {
                    header
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                Section {
                    ForEach(entries) { entry in
                        Button {
                            guard entry.resolution == .matched else { return }
                            Task { await music.play(entries, startingAt: entry) }
                        } label: {
                            TrackRow(entry: entry,
                                     song: music.cachedSong(entry.appleMusicID),
                                     isCurrent: entry.appleMusicID != nil && entry.appleMusicID == currentID)
                        }
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                remove(entry)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                    // Long-press and drag a row to reorder.
                    .onMove(perform: move)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Keep the playing song in view, centred, as the queue moves on.
            .onChange(of: currentID) { _, _ in scrollToCurrent(proxy, animated: true) }
            .onAppear { scrollToCurrent(proxy, animated: false) }
            }
        }
        // Native large title: big at the top, then it settles into the navigation bar as you scroll.
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.large)
        // Now playing, then a launcher that looks like the composer: tapping it slides the
        // conversation up over the crate (keyboard ready), so typing never squeezes this screen.
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                PlayerControls(entries: entries)
                ChatLauncher(placeholder: "Ask HeySelector",
                             onOpen: { showChat = true }, onVoice: { showVoice = true })
                    .padding(.horizontal, 16)
                    .padding(.top, 18)
                    .padding(.bottom, 8)
                    .background(Color.black.ignoresSafeArea(edges: .bottom))
            }
        }
        .fullScreenCover(isPresented: $showChat) {
            ConversationView(title: playlist.name, thread: thread, generator: generator, autofocus: true,
                             onClose: { showChat = false }, onSend: send,
                             onVoice: { showChat = false; showVoice = true })
                .background(Color.black.ignoresSafeArea())
                .preferredColorScheme(.dark)
                .environment(\.openCrate) { crate in
                    showChat = false
                    openCrate(crate)
                }
        }
        .fullScreenCover(isPresented: $showVoice) {
            VoiceModeView(context: playlist.name, respond: voiceTurn) { showChat = true }
        }
        .onAppear {
            // Older crates may still hold songs Apple Music didn't have.
            playlist.removeNotFound(in: context)
            try? context.save()
            if thread == nil { thread = ChatThread.forCrate(playlist, in: context) }
        }
        .task { await music.preload(entries.compactMap(\.appleMusicID)) }
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let entry = entries.first(where: { $0.appleMusicID != nil && $0.appleMusicID == currentID }) else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.4)) { proxy.scrollTo(entry.id, anchor: .center) }
        } else {
            proxy.scrollTo(entry.id, anchor: .center)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !playlist.summary.isEmpty {
                Text(playlist.summary).foregroundStyle(.secondary)
            }
            Text(totalMinutes > 0 ? "\(entries.count) songs · \(totalMinutes) min" : "\(entries.count) songs")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let error = music.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            if !unmatched.isEmpty {
                Button {
                    Task { await retryMatching() }
                } label: {
                    HStack {
                        if isRetrying { ProgressView() }
                        Text(unmatched.count == 1 ? "Retry matching 1 song" : "Retry matching \(unmatched.count) songs")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .disabled(isRetrying)
            }
        }
        .padding(.vertical, 8)
    }

    /// Saves the new order to the local playlist. A queue that's already playing keeps its order.
    private func move(from source: IndexSet, to destination: Int) {
        var reordered = entries
        reordered.move(fromOffsets: source, toOffset: destination)
        for (index, entry) in reordered.enumerated() { entry.position = index }
        playlist.updatedAt = Date()
        try? context.save()
    }

    /// Removes a song from this playlist and closes the gap in the order.
    private func remove(_ entry: PlaylistEntry) {
        context.delete(entry)
        for (index, remaining) in entries.filter({ $0.id != entry.id }).enumerated() {
            remaining.position = index
        }
        playlist.updatedAt = Date()
        try? context.save()
    }

    private func retryMatching() async {
        isRetrying = true
        let pending = unmatched
        for entry in pending { entry.resolution = .pending }
        await music.resolve(pending)
        playlist.removeNotFound(in: context)
        playlist.updatedAt = Date()
        try? context.save()
        isRetrying = false
    }
}

private struct TrackRow: View {
    let entry: PlaylistEntry
    let song: Song?
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.35))
                .frame(width: 22)
                .accessibilityHidden(true)

            Group {
                if let artwork = song?.artwork {
                    ArtworkImage(artwork, width: 44)
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.08))
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.matchedTitle ?? entry.title)
                    .font(.body)
                    .foregroundStyle(isCurrent ? Theme.gold : .primary)
                    .lineLimit(1)
                Text(entry.matchedArtist ?? entry.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)

            switch entry.resolution {
            case .matched:
                if let seconds = entry.durationSeconds {
                    Text(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            case .notFound:
                Label("Not found", systemImage: "questionmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            case .failed:
                Label("Search failed", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            case .pending:
                ProgressView()
            }
        }
        .contentShape(Rectangle())
        .opacity(entry.resolution == .matched || entry.resolution == .pending ? 1 : 0.6)
    }
}

/// The prototype's transport, sitting on the background rather than a card:
/// now playing, gradient scrubber with times, and restart / previous / play / next / shuffle.
private struct PlayerControls: View {
    let entries: [PlaylistEntry]

    @Environment(MusicService.self) private var music
    @ObservedObject private var state = ApplicationMusicPlayer.shared.state

    /// The playing entry, if the player is playing this playlist.
    private var currentEntry: PlaylistEntry? {
        guard let id = music.currentItemID else { return nil }
        return entries.first { $0.appleMusicID == id }
    }

    private var firstPlayable: PlaylistEntry? { entries.first { $0.resolution == .matched } }
    private var showsPause: Bool { music.isPlaying && currentEntry != nil }

    var body: some View {
        let shown = currentEntry ?? firstPlayable
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(shown.map { $0.matchedTitle ?? $0.title } ?? "Nothing to play yet")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text(shown.map { $0.matchedArtist ?? $0.artist } ?? "No songs were found in Apple Music")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Scrubber(time: currentEntry == nil ? 0 : music.playbackTime,
                     duration: shown?.durationSeconds ?? 0,
                     isActive: currentEntry != nil) { music.seek(to: $0) }
                .padding(.top, 14)

            HStack(spacing: 14) {
                TransportButton(systemName: "arrow.counterclockwise", label: "Restart song") {
                    guard currentEntry != nil else { return }
                    music.seek(to: 0)
                }
                TransportButton(systemName: "backward.end.fill", label: "Previous song") {
                    guard currentEntry != nil else { return }
                    Task {
                        if music.playbackTime > 3 {
                            music.seek(to: 0)
                        } else {
                            try? await ApplicationMusicPlayer.shared.skipToPreviousEntry()
                            music.pollPlayer()
                        }
                    }
                }
                Button {
                    Task {
                        if currentEntry == nil {
                            await music.play(entries)
                            music.pollPlayer()
                        } else {
                            await music.togglePlayPause()
                        }
                    }
                } label: {
                    Image(systemName: showsPause ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .frame(width: 60, height: 60)
                        .background(.white, in: Circle())
                        .foregroundStyle(.black)
                }
                .disabled(firstPlayable == nil)
                .accessibilityLabel(showsPause ? "Pause" : "Play")
                TransportButton(systemName: "forward.end.fill", label: "Next song") {
                    guard currentEntry != nil else { return }
                    Task {
                        try? await ApplicationMusicPlayer.shared.skipToNextEntry()
                        music.pollPlayer()
                    }
                }
                TransportButton(systemName: "shuffle", label: "Shuffle", isOn: state.shuffleMode == .songs) {
                    state.shuffleMode = state.shuffleMode == .songs ? .off : .songs
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 6)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22)
        .padding(.top, 110)
        .padding(.bottom, 6)
        // No card: a long, eased fade to pure black, so tracks dim cleanly as they slide down.
        // No blur: blurring the artwork smeared its colors into a muddy band.
        .background(
            LinearGradient(stops: [.init(color: .black.opacity(0), location: 0),
                                   .init(color: .black.opacity(0.2), location: 0.14),
                                   .init(color: .black.opacity(0.45), location: 0.28),
                                   .init(color: .black.opacity(0.72), location: 0.42),
                                   .init(color: .black.opacity(0.9), location: 0.54),
                                   .init(color: .black, location: 0.64),
                                   .init(color: .black, location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
        )
    }
}

private struct TransportButton: View {
    let systemName: String
    let label: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 20))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .foregroundStyle(isOn ? Theme.gold : .white)
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// The playhead: gradient progress, draggable thumb, elapsed and total time.
private struct Scrubber: View {
    let time: Double
    let duration: Double
    let isActive: Bool
    let onSeek: (Double) -> Void
    @State private var dragTime: Double?

    var body: some View {
        let current = dragTime ?? time
        let progress = duration > 0 ? min(max(current / duration, 0), 1) : 0
        VStack(spacing: 2) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.16)).frame(height: 4)
                    Capsule().fill(Theme.brand).frame(width: max(width * progress, 0), height: 4)
                    Circle().fill(.white).frame(width: 14, height: 14)
                        .offset(x: width * progress - 7)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard isActive, duration > 0 else { return }
                            dragTime = min(max(value.location.x / width, 0), 1) * duration
                        }
                        .onEnded { _ in
                            if let dragTime { onSeek(dragTime) }
                            dragTime = nil
                        }
                )
            }
            .frame(height: 22)
            HStack {
                Text(Self.format(current))
                Spacer()
                Text(Self.format(duration))
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.white.opacity(0.62))
        }
        .accessibilityElement()
        .accessibilityLabel("Position in song")
        .accessibilityValue("\(Self.format(current)) of \(Self.format(duration))")
        .accessibilityAdjustableAction { direction in
            guard isActive, duration > 0 else { return }
            let delta: Double = direction == .increment ? 15 : -15
            onSeek(min(max(current + delta, 0), duration))
        }
    }

    static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return "\(total / 60):" + String(format: "%02d", total % 60)
    }
}

/// Now playing, docked at the bottom of the home screen.
struct MiniPlayer: View {
    /// Called with the playing song's catalog ID when the track info is tapped.
    var onOpen: (String) -> Void = { _ in }
    @ObservedObject private var state = ApplicationMusicPlayer.shared.state
    @ObservedObject private var queue = ApplicationMusicPlayer.shared.queue

    var body: some View {
        if let entry = queue.currentEntry {
            HStack(spacing: 12) {
                Button {
                    if let id = entry.item?.id.rawValue { onOpen(id) }
                } label: {
                    HStack(spacing: 12) {
                        if let artwork = entry.artwork {
                            ArtworkImage(artwork, width: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            if let subtitle = entry.subtitle {
                                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the crate")
                Button {
                    Task {
                        if state.playbackStatus == .playing {
                            ApplicationMusicPlayer.shared.pause()
                        } else {
                            try? await ApplicationMusicPlayer.shared.play()
                        }
                    }
                } label: {
                    Image(systemName: state.playbackStatus == .playing ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(state.playbackStatus == .playing ? "Pause" : "Play")
                Button {
                    Task { try? await ApplicationMusicPlayer.shared.skipToNextEntry() }
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Next song")
            }
            .foregroundStyle(.primary)
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.1)))
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
        }
    }
}
