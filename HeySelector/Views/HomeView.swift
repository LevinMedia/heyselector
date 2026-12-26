import SwiftData
import SwiftUI

/// Home, laid out like ChatGPT: a menu button, the prompt in the middle with recent crates
/// above it, and a drawer holding every crate plus new-chat and settings.
struct HomeView: View {
    @Environment(ChatGPTAuth.self) private var auth
    @Environment(MusicService.self) private var music
    @Environment(WakeWordController.self) private var wake
    @Environment(\.modelContext) private var context
    @Query(sort: \Playlist.createdAt, order: .reverse) private var playlists: [Playlist]

    @State private var prompt = ""
    @State private var generator = PlaylistGenerator()
    /// The home conversation, saved and picked back up on launch. Nil means a new chat.
    @State private var thread: ChatThread?
    @State private var loadedThread = false
    @State private var path: [Playlist] = []
    @State private var showConversation = false
    @State private var showDrawer = false
    @State private var showSettings = false
    /// While typing, the composer drops to sit right above the keyboard.
    @State private var composing = false
    /// Home or hands-free, in place. `leaving` is the beat between them, when everything under
    /// the card has faded out and nothing new has come in yet.
    private enum Stage { case home, leaving, handsFree }
    @State private var stage: Stage = .home
    @State private var handsFree: VoiceSession?
    /// Now playing zooms out of the crate's playing row; hands-free mode's card morphs into its artwork.
    /// The screen fading back up after hands-free mode dips out.
    @State private var revealOpacity = 1.0

    private let drawerWidth: CGFloat = 320
    #if DEBUG
    private static let debugFocus = ProcessInfo.processInfo.arguments.contains("-HSFocusComposer")
    #else
    private static let debugFocus = false
    #endif

    var body: some View {
        ZStack(alignment: .leading) {
            NavigationStack(path: $path) {
                ZStack {
                    Theme.background
                    GeometryReader { geometry in
                    VStack(alignment: .leading, spacing: 0) {
                        if stage == .home && (!auth.isConnected || auth.sessionProblem != nil) { reconnectBanner }
                        // The meter card stays exactly here in both modes; hands-free grows out of it.
                        if composing {
                            Spacer(minLength: 24)
                        } else {
                            stageCard(in: geometry.size)
                                .padding(.top, 8)
                        }
                        ZStack(alignment: .top) {
                            if stage == .home {
                                VStack(alignment: .leading, spacing: 0) {
                                    // Type right here; the conversation sheet opens once the request is sent.
                                    Composer(text: $prompt, placeholder: "Ask HeySelector", isBusy: generator.isBusy,
                                             autofocus: Self.debugFocus,
                                             onSend: { send(); showConversation = true },
                                             onVoice: openVoice,
                                             onFocusChange: { focused in
                                                 withAnimation(.snappy(duration: 0.3)) { composing = focused }
                                             })
                                    // Recent crates sit under the composer; they make way for the keyboard while typing.
                                    // Only as many as fit; on short phones, none.
                                    let fit = recentsThatFit(in: geometry.size)
                                    if !composing && fit > 0 { recents(limit: fit).padding(.top, 24) }
                                }
                                .transition(.opacity)
                            }
                            if stage == .handsFree, let session = handsFree {
                                HandsFreeCaption(state: session.handsFreeState)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 14)
                                    .transition(.opacity)
                            }
                        }
                        .padding(.top, composing ? 0 : 16)
                        if composing {
                            Spacer().frame(height: 8)
                        } else {
                            Spacer(minLength: 12)
                            if stage == .handsFree, let session = handsFree {
                                HandsFreeControls(muted: session.muted, onToggleMute: { session.toggleMute() },
                                                  onType: { leaveHandsFree { showConversation = true } },
                                                  onEnd: { leaveHandsFree() })
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 12)
                                    .transition(.opacity)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(maxWidth: 712)
                    .frame(maxWidth: .infinity)
                    }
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
                // Tapping it opens the single view (the crate's list sits underneath).
                .safeAreaInset(edge: .bottom) {
                    if stage == .home {
                        MiniPlayer(onOpen: { _ in wake.showsNowPlaying = true }).padding(.bottom, 6)
                    }
                }
                // The conversation always happens in a sheet over everything, never inline.
                .sheet(isPresented: $showConversation) {
                    HomeConversationSheet(thread: thread, generator: generator, send: send,
                                          onVoice: {
                                              showConversation = false
                                              // After the sheet is away: two presentations can't overlap.
                                              DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openVoice() }
                                          })
                        .environment(\.openCrate) { crate in
                            showConversation = false
                            path = [crate]
                        }
                }
                // Hands-free mode, from here or a crate. It dips in and out (fades through black)
                // rather than sliding.
                .fullScreenCover(isPresented: Binding(get: { wake.showsVoiceCover },
                                                      set: { if !$0 { wake.voiceCoverClosed() } })) {
                    if let request = wake.voiceRequest {
                        VoiceModeView(context: request.context, respond: request.respond,
                                      onKeyboard: request.onKeyboard)
                    }
                }
                .sheet(isPresented: $showSettings) {
                    SettingsSheet(canClearHistory: !PlaylistGenerator.anyBusy, onClearHistory: { thread = nil })
                }
            }
            .offset(x: showDrawer ? drawerWidth : 0)
            // A "Hey Selector" request that needs the selector: the hands-free screen slides up over
            // whatever's here.
            .overlay {
                if let session = wake.session, session.handedToSelector {
                    SelectorPanel(session: session, onDismiss: { wake.dismissSession() },
                                  onOpenChat: { showConversation = true })
                        .transition(.move(edge: .bottom))
                }
            }
            .animation(.snappy(duration: 0.35), value: wake.session?.handedToSelector ?? false)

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
            wake.respond = wakeTurn
            #if DEBUG
            Task { await auth.probeAPIKeyExchange() } // debug-only sign-in → API key test
            #endif
            guard !loadedThread else { return }
            loadedThread = true
            thread = ChatThread.latestHome(in: context)
        }
        // Now playing opening from home: put the playing crate underneath straight away, so there's
        // a row for the zoom to land back in.
        // Song view asked for from here (the mini player): open the playing crate, which shows it.
        .onChange(of: wake.showsNowPlaying) { _, showing in
            guard showing, let crate = music.nowPlaying, path.last?.id != crate.id else { return }
            path = [crate]
        }
        // The in-place session ended on its own: a hand-off (the crate's already opening, so
        // just reset) or a long silence (fold back to home).
        .onChange(of: handsFree?.isOver ?? false) { _, over in
            guard over, let session = handsFree else { return }
            if path.isEmpty {
                leaveHandsFree()
            } else {
                finishHandsFree(session)
                stage = .home
            }
        }
        // Hands-free mode has dipped out: bring this screen back up from black.
        .opacity(revealOpacity)
        .onChange(of: wake.revealTick) { _, _ in
            revealOpacity = 0
            withAnimation(.easeOut(duration: 0.32)) { revealOpacity = 1 }
        }
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            if drag.translation.width < -60 { closeDrawer() }
            if drag.translation.width > 60, path.isEmpty, drag.startLocation.x < 60 {
                withAnimation(.snappy(duration: 0.3)) { showDrawer = true }
            }
        })
    }

    /// Recent crates that fit under the composer (up to five; none if fewer than two would fit).
    private func recentsThatFit(in size: CGSize) -> Int {
        let card = HandsFreeLayout.meterSide(in: size, reserve: 432) + 40
        let banner: CGFloat = (!auth.isConnected || auth.sessionProblem != nil) ? 150 : 0
        let room = size.height - 8 - card - 16 - 58 - 24 - banner - 49 - 16
        let rows = min(5, playlists.count, max(0, Int(room / 42)))
        return rows >= 2 ? rows : 0
    }

    /// The latest crates, with "All" opening the drawer for the full list.
    private func recents(limit: Int) -> some View {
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
            ForEach(playlists.prefix(limit)) { playlist in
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

    /// The pink button on home: hands-free mode right here, growing out of the meter card.
    private func openVoice() {
        guard stage == .home else { return }
        // First everything under the card fades out…
        withAnimation(.easeIn(duration: 0.22)) { stage = .leaving } completion: {
            let session = VoiceSession(respond: voiceTurn)
            handsFree = session
            wake.tapVoiceOpened()
            Task { await session.start() }
            // …then the status grows out of the card and the hands-free controls fade in.
            withAnimation(.smooth(duration: 0.45)) { stage = .handsFree }
        }
    }

    /// The same steps backwards: hands-free parts fade and the status folds back into the card,
    /// then the composer and recents fade back in.
    private func leaveHandsFree(then after: @escaping () -> Void = {}) {
        guard let session = handsFree, stage == .handsFree else { return }
        session.stop()
        withAnimation(.easeIn(duration: 0.24)) { stage = .leaving } completion: {
            finishHandsFree(session)
            withAnimation(.easeOut(duration: 0.32)) { stage = .home }
            after()
        }
    }

    /// Lets standby have the mic back once the session has released it.
    private func finishHandsFree(_ session: VoiceSession) {
        handsFree = nil
        Task { @MainActor in
            await session.released()
            wake.tapVoiceClosed()
        }
    }

    /// Home's meter card. Just the meter, cycling its patterns, on home; in hands-free mode the
    /// status line and log grow out of its bottom edge and it shows the conversation.
    private func stageCard(in size: CGSize) -> some View {
        // Sized for hands-free (the most that ever sits under it), so the card never changes
        // size between modes: status, a two-row log, the caption and the controls.
        let side = HandsFreeLayout.meterSide(in: size, reserve: 432)
        let session = handsFree
        let live = stage == .handsFree
        return ReadoutPanel(state: session?.handsFreeState ?? HandsFreeState(), showsStatus: live, rows: 2) {
            LEDSpectrum(read: { live ? session?.spectrum() : nil }, idleCycle: live ? nil : 8)
                .frame(width: side, height: side)
                .contentShape(Rectangle())
                .onTapGesture { session?.interrupt() }
        }
        .frame(width: side + 40)
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.5), value: min(session?.readout.count ?? 0, 2))
    }

    /// A spoken turn goes into the same saved conversation as typed ones. A new crate opens
    /// and plays once the selector has said its piece.
    private func voiceTurn(_ heard: String, update: @escaping (VoiceUpdate) -> Void) async -> VoiceTurn {
        await voiceTurn(heard, focus: nil, update: update)
    }

    /// A "Hey Selector" turn that isn't a playback command: about the crate that's playing.
    private func wakeTurn(_ heard: String, update: @escaping (VoiceUpdate) -> Void) async -> VoiceTurn {
        await voiceTurn(heard, focus: music.nowPlaying, update: update)
    }

    private func voiceTurn(_ heard: String, focus: Playlist?,
                           update: @escaping (VoiceUpdate) -> Void) async -> VoiceTurn {
        let thread = currentThread()
        guard let outcome = await generator.send(heard, in: thread, focus: focus ?? thread.latestCrate(in: context),
                                                 auth: auth, music: music, context: context,
                                                 onVoice: update) else {
            return VoiceTurn(say: generator.error ?? "Sorry, I missed that. Say it again?")
        }
        guard let crate = outcome.made else { return VoiceTurn(say: outcome.reply) }
        return VoiceTurn(say: VoiceTurn.announce(crate)) {
            path = [crate]
            Task { await music.play(crate.orderedEntries) }
            // Voice stays live: "Hey Selector" listens while the new crate plays.
            wake.carryOverFromVoice()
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
    @Environment(WakeWordController.self) private var wake
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \MemoryNote.createdAt, order: .reverse) private var notes: [MemoryNote]
    @State private var confirmClear = false
    @AppStorage(WakeWordController.enabledKey) private var heySelector = false
    #if DEBUG
    @AppStorage(WakeWordController.voiceProcessingKey) private var wakeVoiceProcessing = true
    @AppStorage(WakeWordController.duckKey) private var wakeDucks = false
    @State private var soundPreview = VoicePreview()
    #endif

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
                Section {
                    NavigationLink {
                        VoiceSettingsView()
                    } label: {
                        LabeledContent("Voice", value: voiceStatus)
                    }
                    Toggle("Hey Selector", isOn: Binding(
                        get: { heySelector },
                        set: { on in Task { await wake.enable(on) } }
                    ))
                } header: {
                    Text("Voice mode")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("While music plays with HeySelector open, say \u{201C}Hey Selector\u{201D} then \u{201C}next\u{201D}, \u{201C}previous\u{201D}, \u{201C}restart\u{201D}, \u{201C}play\u{201D} a song from the crate, or ask for anything else. Listening happens on your iPhone; the mic is on only while music plays.")
                        if heySelector, let problem = wake.problem {
                            Text(problem).foregroundStyle(.orange)
                        }
                    }
                }
                #if DEBUG
                Section {
                    Toggle("Voice processing", isOn: $wakeVoiceProcessing)
                    Toggle("Duck music instead of pausing", isOn: $wakeDucks)
                        .disabled(!wakeVoiceProcessing)
                    LabeledContent("Standby", value: wake.isListening ? "Listening" : "Off")
                    Button("Play opening chime") { soundPreview.play(samples: VoiceSounds.enter) }
                    Button("Play closing chime") { soundPreview.play(samples: VoiceSounds.exit) }
                } header: {
                    Text("Voice device test")
                } footer: {
                    Text("Debug builds only. Voice processing cancels echo and is what can duck the music; standby picks up changes the next time it starts.")
                }
                #endif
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


/// Now playing zooms out of the crate's playing row, and back into it when swiped away. Voice
/// mode keeps the ordinary full-screen presentation.
private struct NowPlayingZoom: ViewModifier {
    let active: Bool
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if active {
            content.navigationTransition(.zoom(sourceID: "now-playing", in: namespace))
        } else {
            content
        }
    }
}
