#if DEBUG
import Foundation

// Debug-only test: can the ChatGPT sign-in be swapped for an OpenAI API key (as the Codex CLI
// does)? Logs only the outcome to Documents/voice.log, never the key, and doesn't keep the key.
// Result on Dec 22, 2026: no. OpenAI's token endpoint rejects HeySelector's client (invalid_client).
extension ChatGPTAuth {
    func probeAPIKeyExchange() async {
        _ = try? await validAccessToken() // refreshes, which may also renew the ID token
        guard let creds = credentials else { voiceDebug("KEYPROBE no credentials"); return }
        let idAge = Self.tokenAgeMinutes(creds.idToken)
        voiceDebug("KEYPROBE client=\(creds.clientID.prefix(24)) scopes=\(creds.scopes.joined(separator: " ")) idToken=\(creds.idToken != nil) idTokenAgeMin=\(idAge)")
        let attempts: [(String, String, String?)] = [
            ("https://auth.openai.com/oauth/token", "urn:ietf:params:oauth:token-type:id_token", creds.idToken),
            ("https://auth.openai.com/api/accounts/oauth/token", "urn:ietf:params:oauth:token-type:id_token", creds.idToken),
            ("https://auth.openai.com/oauth/token", "urn:ietf:params:oauth:token-type:access_token", creds.accessToken),
        ]
        for (url, type, token) in attempts {
            guard let token else { voiceDebug("KEYPROBE skip \(type) (no token)"); continue }
            var request = URLRequest(url: URL(string: url)!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let fields = [
                ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
                ("client_id", creds.clientID),
                ("requested_token", "openai-api-key"),
                ("subject_token", token),
                ("subject_token_type", type),
            ]
            request.httpBody = fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }
                .joined(separator: "&").data(using: .utf8)
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                if let key = json["access_token"] as? String {
                    voiceDebug("KEYPROBE \(url) \(type) -> \(status) GOT TOKEN looksLikeAPIKey=\(key.hasPrefix("sk-")) length=\(key.count)")
                } else {
                    // Error bodies hold codes and messages only.
                    let body = String(data: data, encoding: .utf8).map { String($0.prefix(400)) } ?? ""
                    voiceDebug("KEYPROBE \(url) \(type) -> \(status) \(body)")
                }
            } catch {
                voiceDebug("KEYPROBE \(url) failed: \(error.localizedDescription)")
            }
        }
    }

    private static func tokenAgeMinutes(_ jwt: String?) -> Int {
        guard let part = jwt?.split(separator: ".").dropFirst().first else { return -1 }
        var b64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let iat = claims["iat"] as? Double else { return -1 }
        return Int(Date().timeIntervalSince1970 - iat) / 60
    }
}

/// Appends a line to Documents/voice.log (debug builds only), to pull off the phone with devicectl.
func voiceDebug(_ line: String) {
    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("voice.log")
    let text = "\(Date()) \(line)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    } else {
        try? Data(text.utf8).write(to: url)
    }
}
#endif
