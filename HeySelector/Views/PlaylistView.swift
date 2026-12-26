import MusicKit
import SwiftUI

/// A local playlist: the selector's note, the tracklist with match status, and Play.
/// (The prototype's visualizer lives in Visualizer/ and is set aside for now.)
struct PlaylistView: View {
    let playlist: Playlist

    @Environment(MusicService.self) private var music
    @Environment(WakeWordController.self) private var wake
    @Environment(\.modelContext) private var context
    @State private var isRetrying = false
    @State private var generator = PlaylistGenerator()
    @State private var thread: ChatThread?
    @State private var showChat = false
    @Environment(ChatGPTAuth.self) private var auth
    @Environment(\.openCrate) private var openCrate

    private var entries: [PlaylistEntry] { playlist.orderedEntries }

    // MARK: Song or list

    /// Which middle the screen should show: the playing song on its own, or the tracklist. The
    /// song view needs this crate to be the one playing.
    private var wantedMode: ViewModeSwitch.Mode { wake.showsNowPlaying && playingHere ? .single : .list }
    /// The middle actually on screen. It trails `wantedMode` by a dip: the old middle fades fully
    /// out, then the new one fades up, while everything above and below stays put.
    @State private var shownMode: ViewModeSwitch.Mode?
    @State private var middleOpacity = 1.0
    /// The crate's name sits in the bar once the big one at the top of the list scrolls away (and
    /// always in song view).
    @State private var scrolledPastTitle = false
    @State private var screenWidth: CGFloat = 390

    private var mode: ViewModeSwitch.Mode { shownMode ?? wantedMode }

    private var viewSwitch: some View {
        ViewModeSwitch(mode: mode, singleAvailable: playingHere, chrome: false,
                       onSingle: { wake.showsNowPlaying = true },
                       onList: { wake.showsNowPlaying = false })
    }

    private func dip(to next: ViewModeSwitch.Mode) {
        guard next != mode else { return }
        withAnimation(.easeIn(duration: 0.18)) { middleOpacity = 0 } completion: {
            shownMode = next
            withAnimation(.easeOut(duration: 0.26)) { middleOpacity = 1 }
        }
    }

    /// True when the song playing is from this crate, so there's a single view to show.
    private var playingHere: Bool {
        guard let id = music.currentItemID else { return false }
        return entries.contains { $0.appleMusicID == id }
    }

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

    /// Voice mode about this crate. Home presents it, so a hand-off can swap it for now playing in place.
    private func openVoice() {
        wake.openVoice(.init(context: playlist.name, respond: voiceTurn, onKeyboard: { showChat = true }))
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
            // Voice stays live: "Hey Selector" listens while the new crate plays.
            wake.carryOverFromVoice()
        }
    }
    private var matchedCount: Int { entries.filter { $0.resolution == .matched }.count }
    private var unmatched: [PlaylistEntry] { entries.filter { $0.resolution != .matched } }
    private var totalMinutes: Int { Int(entries.compactMap(\.durationSeconds).reduce(0, +) / 60) }
    private var currentID: String? { music.currentItemID }

    var body: some View {
        ZStack {
            Theme.background
            Group {
                if mode == .single {
                    SongArtwork(name: playlist.name, summary: playlist.summary)
                } else {
                    tracklist
                }
            }
            .opacity(middleOpacity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { screenWidth = $0 }
        .onAppear { if shownMode == nil { shownMode = wantedMode } }
        .onChange(of: wantedMode) { _, next in dip(to: next) }
        // The same bar in both views: back, then the crate's name beside it on the left (once the
        // big one has scrolled away, or always in song view), song or list on the right.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // All the room between the back button and the switch, so the name isn't cut to a few letters.
            // Both views carry the crate's name at the top; the bar shows it once the list scrolls it away.
            BarTitle(title: playlist.name, visible: mode == .list && scrolledPastTitle,
                     width: max(80, screenWidth - 200))
            ToolbarItem(placement: .topBarTrailing) { viewSwitch }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        // The same bottom in both views: what's playing, the playhead and transport, then the composer.
        // Tapping the composer slides the conversation up over the crate, so typing never squeezes this screen.
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                // The list fades out under the controls; the song view has nothing to fade, so it
                // drops that strip and the artwork centres in the real space above the title.
                PlayerControls(entries: entries, framed: mode == .list)
                    .padding(.top, mode == .list ? 0 : 16)
                ChatLauncher(placeholder: "Ask HeySelector",
                             onOpen: { showChat = true }, onVoice: openVoice)
                    .padding(.horizontal, 16)
                    .padding(.top, 18)
                    .padding(.bottom, 8)
                    .background(Color.black.ignoresSafeArea(edges: .bottom))
            }
        }
        .fullScreenCover(isPresented: $showChat) {
            ConversationView(title: playlist.name, thread: thread, generator: generator, autofocus: true,
                             onClose: { showChat = false }, onSend: send,
                             onVoice: {
                                 showChat = false
                                 // After the chat is away: two presentations can't overlap.
                                 DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openVoice() }
                             })
                .background(Color.black.ignoresSafeArea())
                .preferredColorScheme(.dark)
                .environment(\.openCrate) { crate in
                    showChat = false
                    openCrate(crate)
                }
        }
        .onAppear {
            // Older crates may still hold songs Apple Music didn't have.
            playlist.removeNotFound(in: context)
            try? context.save()
            if thread == nil { thread = ChatThread.forCrate(playlist, in: context) }
        }
        .task { await music.preload(entries.compactMap(\.appleMusicID)) }
    }

    /// The tracklist, with the crate's big name at the top.
    private var tracklist: some View {
            ScrollViewReader { proxy in
            List {
                Section {
                    Text(playlist.name)
                        .font(.largeTitle.weight(.bold))
                        .lineLimit(2)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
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
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 44 } action: { _, past in
                scrolledPastTitle = past
            }
            // Keep the playing song in view, centred, as the queue moves on.
            .onChange(of: currentID) { _, _ in scrollToCurrent(proxy, animated: true) }
            // Opens centred on the playing song: if it's near the top or the end, the list can only
            // go so far, so it stays at the top or the bottom. With nothing playing from here, it
            // opens at the top.
            .onAppear { scrollToCurrent(proxy, animated: false) }
            }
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
struct PlayerControls: View {
    let entries: [PlaylistEntry]
    /// Off where the song's title is already shown (the now-playing view).
    var showsTitle = true
    /// The fade to black behind it, for sitting over the tracklist. Off on a backdrop of its own.
    var framed = true

    @Environment(MusicService.self) private var music
    @Environment(WakeWordController.self) private var wake: WakeWordController?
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
            if showsTitle {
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
            // Tapping what's playing opens the single view.
            .contentShape(Rectangle())
            .onTapGesture { if currentEntry != nil { wake?.showsNowPlaying = true } }
            .accessibilityAddTraits(currentEntry != nil ? .isButton : [])
            .accessibilityHint(currentEntry != nil ? "Opens the song on its own" : "")
            }

            Scrubber(time: currentEntry == nil ? 0 : music.playbackTime,
                     duration: shown?.durationSeconds ?? 0,
                     isActive: currentEntry != nil) { music.seek(to: $0) }
                .padding(.top, 14)

            HStack(spacing: 14) {
                TransportButton(systemName: "arrow.counterclockwise", label: "Restart song") {
                    guard currentEntry != nil else { return }
                    music.restart()
                }
                TransportButton(systemName: "backward.end.fill", label: "Previous song") {
                    guard currentEntry != nil else { return }
                    Task {
                        if music.playbackTime > 3 {
                            music.restart()
                        } else {
                            await music.previous()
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
                    Task { await music.next() }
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
        .padding(.top, framed ? 110 : 0)
        .padding(.bottom, 6)
        // No card: a long, eased fade to pure black, so tracks dim cleanly as they slide down.
        // No blur: blurring the artwork smeared its colors into a muddy band.
        .background(framed ? AnyView(
            LinearGradient(stops: [.init(color: .black.opacity(0), location: 0),
                                   .init(color: .black.opacity(0.2), location: 0.14),
                                   .init(color: .black.opacity(0.45), location: 0.28),
                                   .init(color: .black.opacity(0.72), location: 0.42),
                                   .init(color: .black.opacity(0.9), location: 0.54),
                                   .init(color: .black, location: 0.64),
                                   .init(color: .black, location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)) : AnyView(EmptyView())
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

/// Song view's middle: the playing song's artwork, big and square, centred in the space between
/// the bar and the controls (which carry the title, playhead and transport in both views).
private struct SongArtwork: View {
    let name: String
    let summary: String
    @ObservedObject private var queue = ApplicationMusicPlayer.shared.queue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The crate's name and note, the same size and place as at the top of the list, so
            // switching views keeps them still.
            VStack(alignment: .leading, spacing: 14) {
                Text(name)
                    .font(.largeTitle.weight(.bold))
                    .lineLimit(2)
                if !summary.isEmpty {
                    Text(summary)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            artwork
        }
    }

    /// The artwork, square, centred in the space between the note and the song's title.
    private var artwork: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width - 48, geometry.size.height - 24)
            Group {
                if let artwork = queue.currentEntry?.artwork {
                    ArtworkImage(artwork, width: side, height: side)
                } else {
                    Rectangle().fill(.white.opacity(0.08))
                        .overlay(Image(systemName: "music.note").font(.system(size: 60)).foregroundStyle(.white.opacity(0.3)))
                }
            }
            .frame(width: max(side, 0), height: max(side, 0))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement()
        .accessibilityLabel(queue.currentEntry.map { "\($0.title), \($0.subtitle ?? "")" } ?? "Nothing playing")
    }
}

/// The crate's name in the bar, on the left beside the back button: plain text, not a glass button.
private struct BarTitle: ToolbarContent {
    let title: String
    let visible: Bool
    let width: CGFloat

    var body: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) { label }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { label }
        }
    }

    private var label: some View {
        Text(title)
            .font(.headline)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
            .opacity(visible ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: visible)
            .accessibilityAddTraits(.isHeader)
    }
}
