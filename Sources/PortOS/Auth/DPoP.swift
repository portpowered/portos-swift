import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// A DPoP signing key (RFC 9449). The SDK ships ``P256DPoPKey`` (ES256, CryptoKit) on Apple
/// platforms; on Linux, or to keep the key in the Secure Enclave or a keychain, implement this
/// protocol yourself.
public protocol DPoPKey: Sendable {
    /// The JWS `alg`, e.g. `ES256`.
    var algorithm: String { get }
    /// The public key as a JWK (for ES256: `kty`, `crv`, `x`, `y`). Never include private members.
    var publicJWK: [String: String] { get }
    /// Signs the JWS signing input. For ES256, return the 64-byte raw `r || s` signature.
    func sign(_ signingInput: Data) async throws -> Data
}

extension DPoPKey {
    /// The JWK SHA-256 thumbprint (RFC 7638), base64url: the `dpop_jkt` value.
    public var thumbprint: String {
        let required: [String]
        switch publicJWK["kty"] {
        case "EC": required = ["crv", "kty", "x", "y"]
        case "OKP": required = ["crv", "kty", "x"]
        case "RSA": required = ["e", "kty", "n"]
        default: required = publicJWK.keys.sorted()
        }
        let members = required.map { "\(jsonString($0)):\(jsonString(publicJWK[$0] ?? ""))" }
        return Base64URL.encode(SHA256Digest.hash(Data("{\(members.joined(separator: ","))}".utf8)))
    }
}

private func jsonString(_ s: String) -> String {
    String(decoding: (try? JSONCoding.encoder.encode(s)) ?? Data("\"\"".utf8), as: UTF8.self)
}

#if canImport(CryptoKit)
/// An in-memory ES256 (P-256) DPoP key from CryptoKit. Keep one instance for the life of the
/// tokens bound to it.
public struct P256DPoPKey: DPoPKey {
    public let privateKey: P256.Signing.PrivateKey

    /// A new random key.
    public init() { privateKey = P256.Signing.PrivateKey() }

    /// Wraps an existing key, for example one restored from the keychain.
    public init(privateKey: P256.Signing.PrivateKey) { self.privateKey = privateKey }

    public var algorithm: String { "ES256" }

    public var publicJWK: [String: String] {
        let raw = privateKey.publicKey.rawRepresentation  // x || y
        return [
            "kty": "EC", "crv": "P-256",
            "x": Base64URL.encode(raw.prefix(32)), "y": Base64URL.encode(raw.suffix(32)),
        ]
    }

    public func sign(_ signingInput: Data) async throws -> Data {
        try privateKey.signature(for: signingInput).rawRepresentation
    }
}
#endif

/// The DPoP nonces servers have handed out (`DPoP-Nonce`), one per origin.
public actor DPoPNonceStore {
    private var nonces: [String: String] = [:]

    public init() {}

    public func nonce(for url: URL) -> String? { nonces[Self.origin(url)] }

    public func set(_ nonce: String, for url: URL) { nonces[Self.origin(url)] = nonce }

    /// Stores the response's `DPoP-Nonce`, if any.
    public func update(from response: HTTPResponse, url: URL) {
        if let n = response.header("dpop-nonce"), !n.isEmpty { nonces[Self.origin(url)] = n }
    }

    static func origin(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        return url.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }
}

/// Creates DPoP proofs (RFC 9449) with one key and remembers server nonces. Share one instance
/// between ``PortOSAuth`` (token requests) and ``PortOSConfiguration/dpop`` (API requests) so
/// tokens are bound to the key that signs the proofs.
///
/// Proofs are credentials: never log them. The SDK redacts the `DPoP` header in hooks.
public final class DPoP: Sendable {
    public let key: any DPoPKey
    public let nonces: DPoPNonceStore
    let clock: any PortOSClock
    let jti: @Sendable () -> String

    /// - Parameters:
    ///   - key: the signing key.
    ///   - clock: supplies `iat`.
    ///   - jti: a unique id per proof (default: a random UUID).
    public init(
        key: any DPoPKey, clock: any PortOSClock = SystemClock(),
        jti: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.key = key
        nonces = DPoPNonceStore()
        self.clock = clock
        self.jti = jti
    }

    #if canImport(CryptoKit)
    /// A DPoP signer with a new in-memory ES256 key.
    public convenience init(clock: any PortOSClock = SystemClock()) {
        self.init(key: P256DPoPKey(), clock: clock)
    }
    #endif

    /// A proof JWT for one request. `accessToken` adds `ath` (resource requests); the stored nonce
    /// for the URL's origin is included when there is one.
    public func proof(method: String, url: URL, accessToken: String? = nil) async throws -> String {
        let header: JSONValue = [
            "typ": "dpop+jwt", "alg": .string(key.algorithm),
            "jwk": .object(key.publicJWK.mapValues { .string($0) }),
        ]
        var claims: [String: JSONValue] = [
            "htm": .string(method.uppercased()),
            "htu": .string(Self.htu(url)),
            "iat": .number(clock.now().timeIntervalSince1970.rounded(.down)),
            "jti": .string(jti()),
        ]
        if let accessToken {
            claims["ath"] = .string(Base64URL.encode(SHA256Digest.hash(Data(accessToken.utf8))))
        }
        if let nonce = await nonces.nonce(for: url) { claims["nonce"] = .string(nonce) }
        let input = Base64URL.encode(try JSONCoding.encoder.encode(header)) + "."
            + Base64URL.encode(try JSONCoding.encoder.encode(JSONValue.object(claims)))
        let signature = try await key.sign(Data(input.utf8))
        return input + "." + Base64URL.encode(signature)
    }

    /// The `htu` claim: the URL without query and fragment.
    static func htu(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.query = nil
        c.fragment = nil
        return c.string ?? url.absoluteString
    }

    /// Reports whether a 401 asks for a DPoP nonce (`WWW-Authenticate: DPoP error="use_dpop_nonce"`).
    static func isNonceChallenge(_ res: HTTPResponse) -> Bool {
        guard res.statusCode == 401, let w = res.header("www-authenticate") else { return false }
        return w.lowercased().hasPrefix("dpop") && w.contains("use_dpop_nonce")
    }
}
