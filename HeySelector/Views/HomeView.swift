import SwiftData
import SwiftUI

/// Home, laid out like ChatGPT: a menu button, the prompt in the middle with recent crates
/// above it, and a drawer holding every crate plus new-chat and settings.
struct HomeView: View {
    @Environment(ChatGPTAuth.self) private var auth
    @Environment(MusicService.self) private var music
    @Environment(\.modelContext) private var context
    @Query(sort: \Playlist.createdAt, order: .reverse) private var playlists: [Playlist]

    @State private var prompt = ""
    @State private var generator = PlaylistGenerator()
    @State private var path: [Playlist] = []
    @State private var showVoice = false
    @State private var showConversation = false
    @State private var showDrawer = false
    @State private var showSettings = false
    /// While typing, the composer drops to sit right above the keyboard.
    @State private var composing = false

    private let drawerWidth: CGFloat = 320

    var body: some View {
        ZStack(alignment: .leading) {
            NavigationStack(path: $path) {
                ZStack {
                    Theme.background
                    VStack(alignment: .leading, spacing: 0) {
                        if !auth.isConnected || auth.sessionProblem != nil { reconnectBanner }
                        Spacer(minLength: 24)
                        if !playlists.isEmpty { recents.padding(.bottom, 20) }
                        // Type right here; the conversation sheet opens once the request is sent.
                        Composer(text: $prompt, placeholder: "Ask HeySelector", isBusy: generator.isBusy,
                                 onSend: { send(); showConversation = true },
                                 onVoice: { showVoice = true },
                                 onFocusChange: { focused in
                                     withAnimation(.snappy(duration: 0.3)) { composing = focused }
                                 })
                        if composing {
                            Spacer().frame(height: 8)
                        } else {
                            Spacer(minLength: 24)
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(maxWidth: 680)
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            withAnimation(.snappy(duration: 0.3)) { showDrawer = true }
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .foregroundStyle(.white)
                        }
                        .accessibilityLabel("Menu")
                    }
                }
                .navigationDestination(for: Playlist.self) {
                    PlaylistView(playlist: $0).environment(\.openCrate) { crate in path = [crate] }
                }
                // Now playing sits at the bottom; tapping it opens the crate it's playing from.
                .safeAreaInset(edge: .bottom) { MiniPlayer(onOpen: openCrate(for:)).padding(.bottom, 6) }
                // The conversation always happens in a sheet over everything, never inline.
                .sheet(isPresented: $showConversation) {
                    NewCrateSheet(generator: generator, prompt: $prompt, onSend: send,
                                  onVoice: { showConversation = false; showVoice = true },
                                  onOpen: { playlist in
                                      showConversation = false
                                      path.append(playlist)
                                  },
                                  onPlay: { playlist in Task { await music.play(playlist.orderedEntries) } })
                }
                .fullScreenCover(isPresented: $showVoice) {
                    VoiceModeView(context: "New crate", respond: voiceTurn) { showConversation = true }
                }
                .sheet(isPresented: $showSettings) { SettingsSheet() }
            }
            .offset(x: showDrawer ? drawerWidth : 0)
            .overlay {
                if showDrawer {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .offset(x: drawerWidth)
                        .onTapGesture { closeDrawer() }
                        .transition(.opacity)
                }
            }

            if showDrawer {
                Drawer(playlists: playlists,
                       onOpen: { crate in closeDrawer(); path = [crate] },
                       onDelete: delete,
                       onNewChat: { closeDrawer(); path = []; showConversation = true },
                       onSettings: { showSettings = true })
                    .frame(width: drawerWidth)
                    .transition(.move(edge: .leading))
            }
        }
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            if drag.translation.width < -60 { closeDrawer() }
            if drag.translation.width > 60, path.isEmpty, drag.startLocation.x < 60 {
                withAnimation(.snappy(duration: 0.3)) { showDrawer = true }
            }
        })
    }

    /// The five latest crates, with "All" opening the drawer for the full list.
    private var recents: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                // A quiet label over the crate names, so the names read first.
                Text("Recents")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button { withAnimation(.snappy(duration: 0.3)) { showDrawer = true } } label: {
                    HStack(spacing: 3) {
                        Text("All")
                        Image(systemName: "chevron.right").font(.caption.weight(.bold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
            Rectangle()
                .fill(.white.opacity(0.12))
                .frame(height: 0.5)
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
            ForEach(playlists.prefix(5)) { playlist in
                Button {
                    path = [playlist]
                } label: {
                    Text(playlist.name)
                        .font(.system(size: 17))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Shown when the ChatGPT session lapses, instead of sending the user back to onboarding.
    private var reconnectBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("ChatGPT needs to reconnect", systemImage: "exclamationmark.circle")
                .font(.headline)
            Text(auth.sessionProblem ?? auth.lastError ?? "Your ChatGPT session ended.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button {
                Task { await auth.signIn() }
            } label: {
                HStack {
                    if auth.isSigningIn { ProgressView().tint(.black) }
                    Text("Reconnect ChatGPT").font(.subheadline.weight(.semibold))
                }
                .frame(minHeight: 40)
                .padding(.horizontal, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
            .disabled(auth.isSigningIn)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
        .padding(.top, 16)
    }

    private func closeDrawer() {
        withAnimation(.snappy(duration: 0.3)) { showDrawer = false }
    }

    private func delete(_ playlist: Playlist) {
        path.removeAll { $0.id == playlist.id }
        context.delete(playlist)
        try? context.save()
    }

    private func openCrate(for songID: String) {
        guard let crate = playlists.first(where: { $0.orderedEntries.contains { $0.appleMusicID == songID } }) else { return }
        path = [crate]
    }

    /// A spoken request makes a crate the same way a typed one does, then opens and plays it.
    private func voiceTurn(_ request: String) async -> VoiceTurn {
        guard let crate = await generator.generate(prompt: request, auth: auth, music: music, context: context) else {
            return VoiceTurn(say: generator.reply ?? generator.error ?? "Sorry, I missed that. Say it again?")
        }
        let say = [crate.understanding, crate.selectorMessage].filter { !$0.isEmpty }.joined(separator: " ")
        return VoiceTurn(say: say) {
            path = [crate]
            Task { await music.play(crate.orderedEntries) }
        }
    }

    private func send() {
        let request = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !generator.isBusy else { return }
        prompt = ""
        // The thread shows the selector's read, its progress, and its commentary;
        // the user opens or plays the crate when they're ready.
        Task { _ = await generator.generate(prompt: request, auth: auth, music: music, context: context) }
    }
}

/// The slide-out menu: every crate, then new chat and settings at the bottom.
private struct Drawer: View {
    let playlists: [Playlist]
    var onOpen: (Playlist) -> Void
    var onDelete: (Playlist) -> Void
    var onNewChat: () -> Void
    var onSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("HeySelector")
                .font(.system(size: 26, weight: .bold))
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 12)
            List {
                Section {
                    ForEach(playlists) { playlist in
                        Button { onOpen(playlist) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(playlist.name).font(.system(size: 17)).lineLimit(1)
                                Text("\(playlist.entries?.count ?? 0) songs")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) { onDelete(playlist) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("Crates").font(.headline).foregroundStyle(.white).textCase(nil)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            HStack {
                Button(action: onNewChat) {
                    Label("Chat", systemImage: "square.and.pencil")
                        .font(.system(size: 17, weight: .semibold))
                        .padding(.horizontal, 22)
                        .frame(height: 52)
                        .background(Theme.pink, in: Capsule())
                        .foregroundStyle(.white)
                }
                Spacer()
                Button(action: onSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 52, height: 52)
                        .background(Color(white: 0.14), in: Circle())
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("Settings")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
        .frame(maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }
}

/// Settings, slid up from the bottom: the ChatGPT account, model, usage, and disconnect.
private struct SettingsSheet: View {
    @Environment(ChatGPTAuth.self) private var auth
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("ChatGPT") {
                    LabeledContent("Account", value: auth.credentials?.email ?? "Not connected")
                    if !auth.models.isEmpty {
                        Picker("Model", selection: Binding(
                            get: { auth.selectedModel ?? "" },
                            set: { auth.selectModel($0) }
                        )) {
                            ForEach(auth.models) { Text($0.displayName).tag($0.slug) }
                        }
                    }
                    Link(destination: ChatGPTAuth.usageURL) { Label("Usage and limits", systemImage: "chart.bar") }
                }
                Section {
                    Button(role: .destructive) {
                        Task { await auth.signOut(); dismiss() }
                    } label: {
                        Label("Disconnect ChatGPT", systemImage: "xmark.circle")
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// Making a new crate, as a conversation in a sheet over home.
private struct NewCrateSheet: View {
    let generator: PlaylistGenerator
    @Binding var prompt: String
    var onSend: () -> Void
    var onVoice: () -> Void
    var onOpen: (Playlist) -> Void
    var onPlay: (Playlist) -> Void

    @State private var detent: PresentationDetent = .large

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("New crate").font(.headline)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 8)

            ScrollView {
                if generator.request == nil {
                    Text("Tell me a mood, a scene, some artists, or a wild premise. I'll dig the crates.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    CreationThread(generator: generator, onOpen: onOpen, onPlay: onPlay)
                        .padding(20)
                }
            }
            .defaultScrollAnchor(.bottom)

            Composer(text: $prompt, placeholder: "Ask HeySelector",
                     isBusy: generator.isBusy, autofocus: generator.request == nil,
                     onSend: onSend, onVoice: onVoice)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
        .background(Color(white: 0.06))
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackground(Color(white: 0.06))
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }
}
