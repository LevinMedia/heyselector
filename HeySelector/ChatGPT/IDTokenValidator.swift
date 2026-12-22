import Foundation
import Security

/// Validates OpenAI ID tokens: RS256 signature against the published JWKS, then
/// issuer, audience (the issued client ID), expiry, and nonce.
enum IDTokenValidator {
    static let issuer = "https://auth.openai.com"

    struct Claims: Decodable {
        let iss: String
        let sub: String
        let aud: Audience
        let exp: Double
        let nonce: String?
        let email: String?
    }

    enum Audience: Decodable {
        case one(String)
        case many([String])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                self = .one(value)
            } else {
                self = .many(try container.decode([String].self))
            }
        }

        func contains(_ value: String) -> Bool {
            switch self {
            case .one(let audience): audience == value
            case .many(let audiences): audiences.contains(value)
            }
        }
    }

    struct Configuration: Decodable {
        let issuer: String
        let jwks_uri: String
        let revocation_endpoint: String?
    }

    private struct Header: Decodable {
        let alg: String
        let kid: String?
    }

    private struct KeySet: Decodable {
        let keys: [Key]
    }

    private struct Key: Decodable {
        let kid: String?
        let kty: String
        let n: String?
        let e: String?
    }

    static func configuration() async throws -> Configuration {
        let url = URL(string: "\(issuer)/.well-known/openid-configuration")!
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode(Configuration.self, from: data)
    }

    static func validate(_ token: String, clientID: String, nonce: String) async throws -> Claims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let headerData = Data(base64URLEncoded: parts[0]),
              let payloadData = Data(base64URLEncoded: parts[1]),
              let signature = Data(base64URLEncoded: parts[2])
        else { throw AppError("ChatGPT returned an unreadable ID token.") }

        let header = try JSONDecoder().decode(Header.self, from: headerData)
        guard header.alg == "RS256" else { throw AppError("Unsupported ID token algorithm \(header.alg).") }

        let configuration = try await configuration()
        guard let jwksURL = URL(string: configuration.jwks_uri) else { throw AppError("OpenAI's key set URL is invalid.") }
        let (jwksData, _) = try await URLSession.shared.data(from: jwksURL)
        let keySet = try JSONDecoder().decode(KeySet.self, from: jwksData)
        let rsaKeys = keySet.keys.filter { $0.kty == "RSA" }
        guard let jwk = rsaKeys.first(where: { $0.kid == header.kid }) ?? (header.kid == nil ? rsaKeys.first : nil),
              let modulus = jwk.n.flatMap(Data.init(base64URLEncoded:)),
              let exponent = jwk.e.flatMap(Data.init(base64URLEncoded:))
        else { throw AppError("Couldn't find the key that signed the ChatGPT ID token.") }

        let publicKey = try rsaPublicKey(modulus: modulus, exponent: exponent)
        let signedData = Data("\(parts[0]).\(parts[1])".utf8)
        var verifyError: Unmanaged<CFError>?
        guard SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    signedData as CFData, signature as CFData, &verifyError)
        else { throw AppError("The ChatGPT ID token signature didn't verify.") }

        let claims = try JSONDecoder().decode(Claims.self, from: payloadData)
        guard claims.iss == issuer else { throw AppError("The ID token came from an unexpected issuer.") }
        guard claims.aud.contains(clientID) else { throw AppError("The ID token was issued for a different app.") }
        guard Date(timeIntervalSince1970: claims.exp) > Date().addingTimeInterval(-60) else { throw AppError("The ID token has expired.") }
        guard claims.nonce == nonce else { throw AppError("The ID token didn't match this sign-in attempt.") }
        return claims
    }

    /// Builds a SecKey from a JWK's modulus and exponent (DER-encoded PKCS#1 RSAPublicKey).
    private static func rsaPublicKey(modulus: Data, exponent: Data) throws -> SecKey {
        let der = derSequence(derInteger([UInt8](modulus)) + derInteger([UInt8](exponent)))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error) else {
            throw AppError("Couldn't load OpenAI's signing key.")
        }
        return key
    }

    private static func derLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private static func derInteger(_ bytes: [UInt8]) -> [UInt8] {
        var value = Array(bytes.drop(while: { $0 == 0 }))
        if value.isEmpty { value = [0] }
        if value[0] & 0x80 != 0 { value.insert(0, at: 0) }
        return [0x02] + derLength(value.count) + value
    }

    private static func derSequence(_ content: [UInt8]) -> [UInt8] {
        [0x30] + derLength(content.count) + content
    }
}
