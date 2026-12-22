import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import UIKit

/// The saved ChatGPT registration and tokens for this device. Stored in the Keychain.
struct ChatGPTCredentials: Codable {
    var email: String?
    var subject: String
    var clientID: String
    var idToken: String?
    var accessToken: String?
    var refreshToken: String?
    var expiresAt: Date
    var scopes: [String]

    var planEnabled: Bool { scopes.contains(ChatGPTAuth.planScope) }
}

struct ChatGPTModel: Decodable, Identifiable, Hashable {
    let slug: String
    let display_name: String?
    let visibility: String?

    var id: String { slug }
    var displayName: String { display_name ?? slug }
}

/// Sign in with ChatGPT (open-source, ChatGPT plan usage) for a native iOS app.
///
/// Flow: loopback listener on 127.0.0.1 → authorize page in an in-app
/// ASWebAuthenticationSession sheet → callback → PKCE code exchange →
/// ID token validation → credentials in the Keychain.
@MainActor
@Observable
final class ChatGPTAuth {
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = "https://auth.openai.com/api/accounts/oauth/token"
    static let resource = "https://api.openai.com/v1"
    nonisolated static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke \(planScope)"
    static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!
    static let appName = "HeySelector"

    private static let credentialsKey = "chatgpt.credentials"
    private static let pendingClientIDKey = "chatgpt.pending-client-id"
    private static let hostIDKey = "chatgpt.host-id"
    private static let modelKey = "chatgpt.model"
    private static let welcomeShownKey = "chatgpt.plan-welcome-shown"

    private(set) var credentials: ChatGPTCredentials?
    private(set) var isSigningIn = false
    private(set) var models: [ChatGPTModel] = []
    private(set) var selectedModel: String?
    var lastError: String?
    /// Why the saved session stopped working (expired, renewal failed, plan permission missing).
    private(set) var sessionProblem: String?
    var showPlanWelcome = false

    @ObservationIgnored private var refreshTask: Task<ChatGPTCredentials, Error>?
    @ObservationIgnored private let presenter = AuthPresenter()

    /// Signed in, with permission to use the ChatGPT plan.
    var isConnected: Bool { credentials?.accessToken != nil && credentials?.planEnabled == true }

    init() {
        if let data = Keychain.data(for: Self.credentialsKey) {
            credentials = try? JSONDecoder().decode(ChatGPTCredentials.self, from: data)
        }
        selectedModel = UserDefaults.standard.string(forKey: Self.modelKey)
    }

    // MARK: Sign in

    func signIn() async {
        guard !isSigningIn else { return }
        isSigningIn = true
        lastError = nil
        defer { isSigningIn = false }

        do {
            let newCredentials = try await authorize()
            try save(newCredentials)
            Keychain.delete(Self.pendingClientIDKey)
            credentials = newCredentials
            sessionProblem = nil

            guard newCredentials.planEnabled else {
                lastError = "You're signed in, but HeySelector wasn't allowed to use your ChatGPT plan. Connect again and approve plan usage."
                return
            }
            if !UserDefaults.standard.bool(forKey: Self.welcomeShownKey) {
                UserDefaults.standard.set(true, forKey: Self.welcomeShownKey)
                showPlanWelcome = true
            }
            await loadModels()
        } catch is CancellationError {
            // The user closed the sign-in sheet.
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func authorize() async throws -> ChatGPTCredentials {
        let existing = credentials
        let savedClientID = existing?.clientID ?? Keychain.string(for: Self.pendingClientIDKey)
        let isRegistration = savedClientID == nil
        let clientID = savedClientID ?? "dynamic_agent_client"

        let state = Data.random(count: 32).base64URLEncoded
        let nonce = Data.random(count: 32).base64URLEncoded
        let verifier = Data.random(count: 48).base64URLEncoded
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded

        let server = LoopbackServer()
        let port = try await server.start()
        defer { server.stop() }
        let redirectURI = "http://127.0.0.1:\(port)\(LoopbackServer.callbackPath)"

        var params: [(String, String)] = [("client_id", clientID)]
        if isRegistration { params.append(("agent_name_hint", Self.appName)) }
        params.append(("ext_agent_host_id", Self.hostID()))
        if let hint = existing?.idToken { params.append(("id_token_hint", hint)) }
        if let email = existing?.email { params.append(("login_hint", email)) }
        params += [
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", Self.scopes),
            ("resource", Self.resource),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge_method", "S256"),
            ("code_challenge", challenge),
        ]
        let url = URL(string: "\(Self.authorizeURL)?\(formEncode(params))")!

        // The custom scheme never fires: OpenAI redirects to the loopback listener instead.
        // Any completion before the callback arrives means the user dismissed the sheet.
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("heyselector")) { _, error in
            server.fail(error ?? CancellationError())
        }
        session.presentationContextProvider = presenter
        session.prefersEphemeralWebBrowserSession = false
        guard session.start() else { throw AppError("Couldn't open the ChatGPT sign-in sheet.") }

        let callback: URLComponents
        do {
            callback = try await server.waitForCallback()
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw CancellationError()
        }
        session.cancel()

        var query: [String: String] = [:]
        for item in callback.queryItems ?? [] where query[item.name] == nil {
            query[item.name] = item.value ?? ""
        }
        guard query["state"] == state else { throw AppError("The sign-in response didn't match this attempt. Please try again.") }
        if let error = query["error"] {
            throw AppError(error == "access_denied" ? "Sign-in was declined in ChatGPT." : "ChatGPT sign-in failed (\(error)).")
        }
        guard let code = query["code"], !code.isEmpty else { throw AppError("ChatGPT didn't return a sign-in code.") }

        let issuedClientID: String
        if isRegistration {
            guard let registered = query["client_id"], !registered.isEmpty, registered != "dynamic_agent_client" else {
                throw AppError("ChatGPT didn't finish registering HeySelector. Please try again.")
            }
            issuedClientID = registered
            // Keep the registration even if the code exchange fails, so a retry reuses it.
            Keychain.set(registered, for: Self.pendingClientIDKey)
        } else {
            if let returned = query["client_id"], !returned.isEmpty, returned != clientID {
                throw AppError("ChatGPT returned a different app registration. Please try again.")
            }
            issuedClientID = clientID
        }

        let token = try await tokenRequest([
            ("grant_type", "authorization_code"),
            ("client_id", issuedClientID),
            ("code", code),
            ("code_verifier", verifier),
            ("redirect_uri", redirectURI),
            ("resource", Self.resource),
        ])
        guard let idToken = token.id_token else { throw AppError("ChatGPT didn't return an ID token.") }
        let claims = try await IDTokenValidator.validate(idToken, clientID: issuedClientID, nonce: nonce)

        return ChatGPTCredentials(
            email: claims.email ?? existing?.email,
            subject: claims.sub,
            clientID: issuedClientID,
            idToken: idToken,
            accessToken: token.access_token,
            refreshToken: token.refresh_token,
            expiresAt: Date().addingTimeInterval(token.expires_in ?? 3600),
            scopes: Self.splitScopes(token.scope ?? query["scope"] ?? "")
        )
    }

    // MARK: Tokens

    /// Returns a usable access token, refreshing it first if it's about to expire.
    func validAccessToken() async throws -> String {
        guard let current = credentials, let accessToken = current.accessToken else {
            throw AppError("Connect ChatGPT first.")
        }
        if current.expiresAt.timeIntervalSinceNow > 120 { return accessToken }

        if let refreshTask {
            return try await refreshTask.value.accessToken ?? ""
        }
        let task = Task { try await self.refresh(current) }
        refreshTask = task
        defer { refreshTask = nil }
        guard let refreshed = try await task.value.accessToken else { throw AppError("Connect ChatGPT again.") }
        return refreshed
    }

    private func refresh(_ current: ChatGPTCredentials) async throws -> ChatGPTCredentials {
        guard let refreshToken = current.refreshToken else {
            throw AppError("Your ChatGPT session ended. Please connect again.")
        }
        do {
            let token = try await tokenRequest([
                ("grant_type", "refresh_token"),
                ("client_id", current.clientID),
                ("refresh_token", refreshToken),
                ("resource", Self.resource),
            ])
            var updated = current
            updated.accessToken = token.access_token
            updated.refreshToken = token.refresh_token ?? refreshToken
            updated.expiresAt = Date().addingTimeInterval(token.expires_in ?? 3600)
            // Refresh omits `scope` to retain the grant, so an empty or missing scope keeps the saved one.
            let refreshedScopes = Self.splitScopes(token.scope ?? "")
            if !refreshedScopes.isEmpty { updated.scopes = refreshedScopes }
            if let idToken = token.id_token { updated.idToken = idToken }
            try save(updated)
            credentials = updated
            sessionProblem = updated.planEnabled
                ? nil
                : "ChatGPT renewed your session without plan permission (scopes: \(updated.scopes.joined(separator: " ")))."
            return updated
        } catch let error as OAuthError {
            sessionProblem = "Couldn't renew your ChatGPT session (\(error.code ?? "HTTP \(error.status)")\(error.detail.map { ": \($0)" } ?? ""))."
            if error.isUnusableRefreshToken {
                var cleared = current
                cleared.accessToken = nil
                cleared.refreshToken = nil
                try? save(cleared)
                credentials = cleared
            }
            throw AppError(sessionProblem ?? "Your ChatGPT session expired. Please reconnect.")
        }
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let expires_in: Double?
        let scope: String?
    }

    struct OAuthError: LocalizedError {
        let status: Int
        let code: String?
        let detail: String?

        var isUnusableRefreshToken: Bool {
            ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
             "refresh_token_invalidated", "refresh_token_reused"].contains(code ?? "")
        }

        var errorDescription: String? {
            "ChatGPT sign-in failed (\(code ?? "HTTP \(status)"))" + (detail.map { ": \($0)" } ?? ".")
        }
    }

    private func tokenRequest(_ params: [(String, String)]) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: Self.tokenURL)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(formEncode(params).utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            var code = json?["error"] as? String
            var detail = json?["error_description"] as? String
            if let nested = json?["error"] as? [String: Any] {
                code = nested["code"] as? String ?? nested["type"] as? String
                detail = nested["message"] as? String
            }
            throw OAuthError(status: status, code: code, detail: detail)
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    /// Called when OpenAI rejects a token that still looked valid, so home can offer Reconnect.
    func noteRejected(_ detail: String) {
        sessionProblem = "ChatGPT rejected the saved session (\(detail))."
    }

    // MARK: Models

    func loadModels() async {
        do {
            let token = try await validAccessToken()
            var request = URLRequest(url: URL(string: "\(Self.resource)/models")!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                throw AppError("HTTP \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
            }
            struct ModelList: Decodable { let models: [ChatGPTModel] }
            let listed = try JSONDecoder().decode(ModelList.self, from: data).models.filter { $0.visibility == "list" }
            models = listed
            if !listed.contains(where: { $0.slug == selectedModel }) {
                selectModel(listed.first?.slug)
            }
        } catch {
            lastError = "Couldn't load your ChatGPT models. \(error.localizedDescription)"
        }
    }

    func selectModel(_ slug: String?) {
        selectedModel = slug
        UserDefaults.standard.set(slug, forKey: Self.modelKey)
    }

    // MARK: Sign out

    /// Revokes the renewable session and clears tokens, keeping the registration for a later sign-in.
    func signOut() async {
        guard var current = credentials else { return }
        if let refreshToken = current.refreshToken,
           let endpoint = try? await IDTokenValidator.configuration().revocation_endpoint,
           let url = URL(string: endpoint) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(formEncode([
                ("token", refreshToken),
                ("token_type_hint", "refresh_token"),
                ("client_id", current.clientID),
            ]).utf8)
            _ = try? await URLSession.shared.data(for: request)
        }
        current.accessToken = nil
        current.refreshToken = nil
        current.idToken = nil
        current.scopes = []
        try? save(current)
        credentials = current
        models = []
    }

    // MARK: Storage

    private func save(_ credentials: ChatGPTCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        guard Keychain.set(data, for: Self.credentialsKey) else {
            throw AppError("Couldn't save your ChatGPT sign-in to the Keychain.")
        }
    }

    /// A stable, opaque identifier for this device as an OpenAI "agent host".
    private static func hostID() -> String {
        if let existing = Keychain.string(for: hostIDKey) { return existing }
        let id = "urn:uuid:\(UUID().uuidString.lowercased())"
        Keychain.set(id, for: hostIDKey)
        return id
    }

    private static func splitScopes(_ scope: String) -> [String] {
        scope.split(whereSeparator: { $0 == " " || $0 == "+" }).map(String.init)
    }
}

/// Anchors the sign-in sheet to the app's key window.
private final class AuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
            return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
        }
    }
}
