import SwiftData
import SwiftUI

@main
struct HeySelectorApp: App {
    @State private var auth = ChatGPTAuth()
    @State private var music = MusicService()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(auth)
                .environment(music)
                .preferredColorScheme(.dark)
                .tint(Theme.gold)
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
    @Environment(\.openURL) private var openURL
    @AppStorage("onboardingComplete") private var onboardingComplete = false

    var body: some View {
        @Bindable var auth = auth
        Group {
            // Once set up, stay on home even if the ChatGPT session lapses; home offers Reconnect.
            if onboardingComplete && auth.credentials != nil && music.isAuthorized {
                HomeView()
            } else {
                OnboardingView { onboardingComplete = true }
            }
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
