import Foundation
import Security

/// A user-facing error with a plain message.
struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A cited web page. Only http(s) links are kept.
struct Source: Codable, Hashable, Identifiable {
    let title: String
    let url: String

    var id: String { url }
    var link: URL? { URL(string: url) }
    /// Short label for a link chip: the page title, or its domain.
    var label: String {
        if !title.isEmpty { return title }
        return link?.host()?.replacingOccurrences(of: "www.", with: "") ?? url
    }

    init?(title: String, url: String) {
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else { return nil }
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.url = url
    }
}

/// What the selector did to make a crate, kept so the user can look back at it.
struct WorkLog: Codable, Hashable {
    var seconds: Double
    var searches: [String]
    var picked: Int
    var found: Int
    /// "Artist — Title" for songs Apple Music didn't have, which were left out.
    var leftOut: [String]
    var sources: [Source]
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        self.init(base64Encoded: base64)
    }

    static func random(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }
}

/// Percent-encodes every value strictly (RFC 3986 unreserved characters only).
func formEncode(_ params: [(String, String)]) -> String {
    let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return params
        .map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")" }
        .joined(separator: "&")
}

/// Generic-password storage in the iOS Keychain, readable only on this device after first unlock.
enum Keychain {
    private static let service = "com.levinmedia.heyselector"

    static func data(for account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func string(for account: String) -> String? {
        data(for: account).map { String(decoding: $0, as: UTF8.self) }
    }

    @discardableResult
    static func set(_ data: Data, for account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(base.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func set(_ string: String, for account: String) -> Bool {
        set(Data(string.utf8), for: account)
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Voice-mode diagnostics, printed to the console in Debug builds only (never words or audio).
func voiceLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    debugLine("[voice] \(message())")
    #endif
}

/// Timing for a chat turn (requests, searches, tool calls, matching), printed in Debug builds only.
func turnLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    debugLine("[turn] \(message())")
    #endif
}

/// Writes a line to standard error, which isn't buffered, so the last lines before a crash or a
/// relaunch still reach the console.
private func debugLine(_ line: String) {
    let time = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().secondFraction(.fractional(2)))
    FileHandle.standardError.write(Data(("\(time) \(line)\n").utf8))
}
