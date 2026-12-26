import SwiftData
import SwiftUI

@main
struct HeySelectorApp: App {
    @State private var auth = ChatGPTAuth()
    @State private var music: MusicService
    /// "Hey Selector" standby, which listens only while music plays and the app is on screen.
    @State private var wake: WakeWordController
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
        // Debug builds launched with -HSResetData start with an empty database (crates, chats,
        // memory). Sign-ins, keys, settings and downloaded models are kept.
        if ProcessInfo.processInfo.arguments.contains("-HSResetData") {
            let folder = URL.applicationSupportDirectory
            for name in ["default.store", "default.store-shm", "default.store-wal"] {
                let file = folder.appending(path: name)
                if (try? FileManager.default.removeItem(at: file)) != nil { voiceLog("reset: deleted \(name)") }
            }
        }
        #endif
        let music = MusicService()
        _music = State(initialValue: music)
        _wake = State(initialValue: WakeWordController(music: music))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(auth)
                .environment(music)
                .environment(wake)
                .preferredColorScheme(.dark)
                .tint(Theme.gold)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // Only leaving for the background stands voice down. Inactive (a banner, Control
                    // Center, the app switcher peeking) is still on screen.
                    wake.setSceneActive(phase != .background)
                }
        }
        .modelContainer(for: [Playlist.self, PlaylistEntry.self, ChatThread.self, ChatMessage.self, MemoryNote.self])
    }
}

enum Theme {
    static let violet = Color(red: 0.353, green: 0.247, blue: 0.949)
    static let pink = Color(red: 0.949, green: 0.302, blue: 0.702)
    static let gold = Color(red: 1.0, green: 0.8, blue: 0.451)
    static let brand = LinearGradient(colors: [violet, pink, gold], startPoint: .leading, endPoint: .trailing)

    /// The dark stage behind every screen, with a faint violet glow in the top left and pink in the bottom right.
    static var background: some View {
        ZStack {
            Color.black
            // Several stops ease the falloff so the glow has no visible edge.
            RadialGradient(stops: [.init(color: violet.opacity(0.32), location: 0),
                                   .init(color: violet.opacity(0.18), location: 0.3),
                                   .init(color: violet.opacity(0.07), location: 0.6),
                                   .init(color: .clear, location: 1)],
                           center: .topLeading, startRadius: 0, endRadius: 620)
            RadialGradient(stops: [.init(color: pink.opacity(0.14), location: 0),
                                   .init(color: pink.opacity(0.08), location: 0.3),
                                   .init(color: pink.opacity(0.03), location: 0.6),
                                   .init(color: .clear, location: 1)],
                           center: .bottomTrailing, startRadius: 0, endRadius: 620)
        }
        .ignoresSafeArea()
    }
}

struct RootView: View {
    @Environment(ChatGPTAuth.self) private var auth
    @Environment(MusicService.self) private var music
    @Environment(WakeWordController.self) private var wake
    @Environment(\.openURL) private var openURL
    @AppStorage("onboardingComplete") private var onboardingComplete = false

    var body: some View {
        @Bindable var auth = auth
        Group {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-HSHandsFreeDemo") {
                HandsFreeDemo()
            } else if ProcessInfo.processInfo.arguments.contains("-HSForceHome") {
                HomeView()
            } else if ProcessInfo.processInfo.arguments.contains("-HSTypingDemo") {
                // The home composer on its own, to check typing renders.
                TypingDemo()
            } else if ProcessInfo.processInfo.arguments.contains("-HSComposerDemo") {
                // The composer while voice is live, without a microphone or a crate.
                VStack {
                    Spacer()
                    ChatLauncher(placeholder: "Ask HeySelector", onOpen: {}, onVoice: {})
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                .background(Theme.background)
                .onAppear { wake.debugPretendLive() }
            } else if onboardingComplete && auth.credentials != nil && music.isAuthorized {
                HomeView()
            } else {
                OnboardingView { onboardingComplete = true }
            }
            #else
            // Once set up, stay on home even if the ChatGPT session lapses; home offers Reconnect.
            if onboardingComplete && auth.credentials != nil && music.isAuthorized {
                HomeView()
            } else {
                OnboardingView { onboardingComplete = true }
            }
            #endif
        }
        .task {
            await music.refresh()
            if auth.isConnected { await auth.loadModels() }
        }
        .alert("You're using your ChatGPT plan", isPresented: $auth.showPlanWelcome) {
            Button("Got it", role: .cancel) {}
            Button("Manage usage") { openURL(ChatGPTAuth.usageURL) }
        } message: {
            Text("Song requests in HeySelector use your ChatGPT plan. You can review and manage usage in ChatGPT settings.")
        }
    }
}

#if DEBUG
private struct TypingDemo: View {
    @State private var text = ProcessInfo.processInfo.arguments.contains("-HSTypingEmpty") ? "" : "Something for a rainy drive"
    var body: some View {
        VStack {
            Spacer()
            Composer(text: $text, placeholder: "Ask HeySelector", autofocus: true, onSend: {}, onVoice: {})
                .padding(.horizontal, 16)
        }
        .background(Theme.background)
    }
}
#endif
