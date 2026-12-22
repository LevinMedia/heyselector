import MusicKit
import SwiftUI

/// First run: connect ChatGPT, connect Apple Music, then go.
struct OnboardingView: View {
    var onFinish: () -> Void

    @Environment(ChatGPTAuth.self) private var auth
    @Environment(MusicService.self) private var music
    @Environment(\.openURL) private var openURL
    @State private var showSubscriptionOffer = false

    var body: some View {
        ZStack {
            Theme.background
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    chatGPTStep
                    appleMusicStep
                    Button(action: onFinish) {
                        Text("Start selecting")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.gold)
                    .foregroundStyle(.black)
                    .disabled(!(auth.isConnected && music.isAuthorized))
                    Text("No HeySelector account. Your playlists stay on this device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                .padding(24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        .musicSubscriptionOffer(isPresented: $showSubscriptionOffer)
        .onChange(of: showSubscriptionOffer) { _, isShowing in
            if !isShowing { Task { await music.refreshSubscription() } }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HeySelector")
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(Theme.brand)
            Text("You're the selector. I'll dig the crates.")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 40)
    }

    private var chatGPTStep: some View {
        StepCard(number: 1, title: "Connect ChatGPT",
                 detail: "Uses your ChatGPT plan (Go, Plus, or Pro). No API key, nothing extra to pay.",
                 isDone: auth.isConnected,
                 doneLabel: auth.credentials?.email.map { "Connected as \($0)" } ?? "Connected") {
            Button {
                Task { await auth.signIn() }
            } label: {
                HStack {
                    if auth.isSigningIn { ProgressView().tint(.black) }
                    Text("Continue with ChatGPT").font(.headline)
                }
                .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
            .disabled(auth.isSigningIn)

            if let error = auth.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private var appleMusicStep: some View {
        StepCard(number: 2, title: "Connect Apple Music",
                 detail: "Uses the Apple Account on this device. HeySelector searches and plays songs; it never reads your library.",
                 isDone: music.isAuthorized,
                 doneLabel: music.subscriptionChecked && !music.canPlayCatalog
                    ? "Connected, but full songs need an Apple Music subscription"
                    : "Connected") {
            switch music.authorization {
            case .denied, .restricted:
                Text("Apple Music access is turned off for HeySelector.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            default:
                Button {
                    Task { await music.connect() }
                } label: {
                    Text("Connect Apple Music")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
            }
        } extra: {
            if music.isAuthorized && music.subscriptionChecked && !music.canPlayCatalog && music.canBecomeSubscriber {
                Button("Try Apple Music") { showSubscriptionOffer = true }
                    .font(.subheadline.weight(.semibold))
            }
        }
    }
}

/// One numbered connection step.
private struct StepCard<Action: View, Extra: View>: View {
    let number: Int
    let title: String
    let detail: String
    let isDone: Bool
    let doneLabel: String
    @ViewBuilder var action: () -> Action
    @ViewBuilder var extra: () -> Extra

    init(number: Int, title: String, detail: String, isDone: Bool, doneLabel: String,
         @ViewBuilder action: @escaping () -> Action,
         @ViewBuilder extra: @escaping () -> Extra = { EmptyView() }) {
        self.number = number
        self.title = title
        self.detail = detail
        self.isDone = isDone
        self.doneLabel = doneLabel
        self.action = action
        self.extra = extra
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(isDone ? AnyShapeStyle(Theme.gold) : AnyShapeStyle(.white.opacity(0.12)))
                    if isDone {
                        Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.black)
                    } else {
                        Text("\(number)").font(.footnote.bold())
                    }
                }
                .frame(width: 28, height: 28)
                Text(title).font(.title3.weight(.semibold))
            }
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
            if isDone {
                Label(doneLabel, systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(Theme.gold)
            } else {
                action()
            }
            extra()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.1)))
    }
}
