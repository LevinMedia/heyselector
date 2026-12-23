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
    /// The home conversation, saved and picked back up on launch. Nil means a new chat.
    @State private var thread: ChatThread?
    @State private var loadedThread = false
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
                            // Recent crates sit under the composer; they make way for the keyboard while typing.
                            if !playlists.isEmpty { recents.padding(.top, 24) }
                            Spacer(minLength: 24)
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
                    HomeConversationSheet(thread: thread, generator: generator, send: send,
                                          onVoice: { showConversation = false; showVoice = true })
                        .environment(\.openCrate) { crate in
                            showConversation = false
                            path = [crate]
                        }
                }
                .fullScreenCover(isPresented: $showVoice) {
                    VoiceModeView(context: "HeySelector", respond: voiceTurn) { showConversation = true }
                }
                .sheet(isPresented: $showSettings) {
                    SettingsSheet(canClearHistory: !PlaylistGenerator.anyBusy, onClearHistory: { thread = nil })
                }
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
                       onNewChat: { closeDrawer(); path = []; thread = nil; showConversation = true },
                       onSettings: { showSettings = true })
                    .frame(width: drawerWidth)
                    .transition(.move(edge: .leading))
            }
        }
        .onAppear {
            // Starts OpenAI voice, which also clears out the earlier on-device voice models.
            _ = OpenAIVoice.shared
            #if DEBUG
            Task { await auth.probeAPIKeyExchange() } // debug-only sign-in → API key test
            #endif
            guard !loadedThread else { return }
            loadedThread = true
            thread = ChatThread.latestHome(in: context)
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
        ChatThread.deleteThread(forCrate: playlist.id, in: context)
        context.delete(playlist)
        try? context.save()
    }

    private func openCrate(for songID: String) {
        guard let crate = playlists.first(where: { $0.orderedEntries.contains { $0.appleMusicID == songID } }) else { return }
        path = [crate]
    }

    /// The home chat, created when its first message is sent.
    private func currentThread() -> ChatThread {
        if let thread { return thread }
        let fresh = ChatThread()
        context.insert(fresh)
        thread = fresh
        return fresh
    }

    /// A spoken turn goes into the same saved conversation as typed ones. A new crate opens
    /// and plays once the selector has said its piece.
    private func voiceTurn(_ heard: String, update: @escaping (VoiceUpdate) -> Void) async -> VoiceTurn {
        let thread = currentThread()
        guard let outcome = await generator.send(heard, in: thread, focus: thread.latestCrate(in: context),
                                                 auth: auth, music: music, context: context,
                                                 onVoice: update) else {
            return VoiceTurn(say: generator.error ?? "Sorry, I missed that. Say it again?")
        }
        guard let crate = outcome.made else { return VoiceTurn(say: outcome.reply) }
        return VoiceTurn(say: VoiceTurn.announce(crate)) {
            path = [crate]
            Task { await music.play(crate.orderedEntries) }
        }
    }

    /// Sends what's typed in the home composer.
    private func send() {
        let request = prompt
        prompt = ""
        send(request)
    }

    private func send(_ request: String) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !generator.isBusy else { return }
        let thread = currentThread()
        // The thread shows the selector's read, its progress, and its reply;
        // the user opens or plays a crate when they're ready.
        Task {
            await generator.send(request, in: thread, focus: thread.latestCrate(in: context),
                                 auth: auth, music: music, context: context)
        }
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
    /// Off while any reply (home or a crate's chat) is in progress, so a turn never saves into a deleted thread.
    var canClearHistory = true
    var onClearHistory: () -> Void

    @Environment(ChatGPTAuth.self) private var auth
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \MemoryNote.createdAt, order: .reverse) private var notes: [MemoryNote]
    @State private var confirmClear = false

    @AppStorage(OpenAIVoice.voiceKey) private var openAIVoice = OpenAIVoice.defaultVoice

    private var voiceStatus: String {
        let openAI = OpenAIVoice.shared
        guard openAI.hasKey else { return "Add OpenAI key" }
        if case .problem = openAI.status { return "Check OpenAI key" }
        return "OpenAI \u{00B7} \(openAIVoice.capitalized)"
    }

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
                Section("Voice mode") {
                    NavigationLink {
                        VoiceSettingsView()
                    } label: {
                        LabeledContent("Voice", value: voiceStatus)
                    }
                }
                Section {
                    NavigationLink {
                        MemoryList()
                    } label: {
                        LabeledContent("Memory", value: notes.isEmpty ? "Nothing yet" : "\(notes.count)")
                    }
                    Button("Clear chat history", role: .destructive) { confirmClear = true }
                        .disabled(!canClearHistory)
                } header: {
                    Text("Conversation")
                } footer: {
                    Text("HeySelector keeps your chats and what it learns about your taste on this iPhone, and sends them to ChatGPT with your requests.")
                }
                Section {
                    Button(role: .destructive) {
                        Task { await auth.signOut(); dismiss() }
                    } label: {
                        Label("Disconnect ChatGPT", systemImage: "xmark.circle")
                    }
                }
            }
            .confirmationDialog("Clear all chat history?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear chat history", role: .destructive) {
                    guard !PlaylistGenerator.anyBusy else { return }
                    try? context.delete(model: ChatMessage.self)
                    try? context.delete(model: ChatThread.self)
                    try? context.save()
                    onClearHistory()
                }
            } message: {
                Text("Your crates stay. What HeySelector remembers about your taste stays too; manage that under Memory.")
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

/// The home conversation, in a sheet over home.
private struct HomeConversationSheet: View {
    let thread: ChatThread?
    let generator: PlaylistGenerator
    var send: (String) -> Void
    var onVoice: () -> Void

    @State private var detent: PresentationDetent = .large

    var body: some View {
        ConversationView(title: "HeySelector", thread: thread, generator: generator,
                         emptyHint: "Tell me a mood, a scene, some artists, or a wild premise. I'll dig the crates.",
                         autofocus: thread == nil && !generator.isRunning,
                         onSend: send, onVoice: onVoice)
            .background(Color(white: 0.06))
            .presentationDetents([.medium, .large], selection: $detent)
            .presentationBackground(Color(white: 0.06))
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.dark)
    }
}

/// What the selector remembers about the user, with swipe to forget.
private struct MemoryList: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \MemoryNote.createdAt, order: .reverse) private var notes: [MemoryNote]

    var body: some View {
        List {
            if notes.isEmpty {
                Text("As you talk, HeySelector remembers lasting things about your taste, like artists you love or sounds you can't stand.")
                    .foregroundStyle(.secondary)
            }
            ForEach(notes) { note in
                Text(note.text)
            }
            .onDelete { offsets in
                for index in offsets { context.delete(notes[index]) }
                try? context.save()
            }
        }
        .navigationTitle("Memory")
        .toolbar {
            if !notes.isEmpty {
                Button("Forget all", role: .destructive) {
                    try? context.delete(model: MemoryNote.self)
                    try? context.save()
                }
            }
        }
    }
}
