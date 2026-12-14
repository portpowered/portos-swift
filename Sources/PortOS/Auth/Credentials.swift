import Foundation

/// The token type of an access token: `Bearer` or `DPoP` (case-insensitive).
public struct TokenType: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let bearer = TokenType(rawValue: "Bearer")
    public static let dpop = TokenType(rawValue: "DPoP")

    public var isDPoP: Bool { rawValue.caseInsensitiveCompare("DPoP") == .orderedSame }
    public var description: String { rawValue }
}

/// An access token and its type. Its description never shows the token.
public struct AccessToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String
    public let tokenType: TokenType

    public init(_ value: String, tokenType: TokenType = .bearer) {
        self.value = value
        self.tokenType = tokenType
    }

    public var description: String { "AccessToken(\(tokenType), REDACTED)" }
    public var debugDescription: String { description }
}

/// What the client asks for a token before every authenticated request, and tells when the
/// server rejected one with 401 (the client then asks once more and retries the request once).
public protocol CredentialProvider: Sendable {
    /// The access token for the next request.
    func accessToken() async throws -> AccessToken
    /// The server answered 401 to a request carrying `token`: drop it if it is still current.
    func invalidate(_ token: AccessToken) async
}

extension CredentialProvider {
    public func invalidate(_ token: AccessToken) async {}
}

/// A fixed access token (for scripts and tests).
public struct StaticTokenCredential: CredentialProvider {
    let token: AccessToken

    public init(_ token: String, tokenType: TokenType = .bearer) {
        self.token = AccessToken(token, tokenType: tokenType)
    }

    public func accessToken() async throws -> AccessToken { token }
}

/// Tokens from your own code: called before every request, so cache inside it.
public struct TokenProviderCredential: CredentialProvider {
    let fetch: @Sendable () async throws -> AccessToken
    let onInvalid: (@Sendable (AccessToken) async -> Void)?

    /// - Parameters:
    ///   - fetch: returns the current token.
    ///   - onInvalid: called when the server rejected a token with 401.
    public init(
        _ fetch: @escaping @Sendable () async throws -> AccessToken,
        onInvalid: (@Sendable (AccessToken) async -> Void)? = nil
    ) {
        self.fetch = fetch
        self.onInvalid = onInvalid
    }

    public func accessToken() async throws -> AccessToken { try await fetch() }
    public func invalidate(_ token: AccessToken) async { await onInvalid?(token) }
}

extension CredentialProvider where Self == StaticTokenCredential {
    /// A fixed access token: `credentials: .token("...")`.
    public static func token(_ token: String, tokenType: TokenType = .bearer) -> StaticTokenCredential {
        StaticTokenCredential(token, tokenType: tokenType)
    }
}

extension CredentialProvider where Self == TokenProviderCredential {
    /// Tokens from a closure: `credentials: .provider { try await myStore.token() }`.
    public static func provider(_ fetch: @escaping @Sendable () async throws -> String) -> TokenProviderCredential {
        TokenProviderCredential { AccessToken(try await fetch()) }
    }
}

/// The tokens an OAuth token endpoint returned. Its description never shows them.
public struct TokenSet: Codable, Hashable, Sendable, CustomStringConvertible {
    public var accessToken: String
    public var tokenType: TokenType
    /// When the access token expires (from `expires_in`), if the server said.
    public var expiresAt: Date?
    /// The refresh token, if any. Refresh tokens rotate: store the newest one.
    public var refreshToken: String?
    public var scope: String?

    public init(accessToken: String, tokenType: TokenType = .bearer, expiresAt: Date? = nil, refreshToken: String? = nil, scope: String? = nil) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.expiresAt = expiresAt
        self.refreshToken = refreshToken
        self.scope = scope
    }

    public var access: AccessToken { AccessToken(accessToken, tokenType: tokenType) }

    public var description: String {
        "TokenSet(\(tokenType), expiresAt: \(expiresAt.map { "\($0)" } ?? "nil"), refreshToken: \(refreshToken == nil ? "nil" : "REDACTED"), scope: \(scope ?? "nil"))"
    }

    enum CodingKeys: String, CodingKey {
        case accessToken, tokenType, expiresAt, refreshToken, scope
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try c.decode(String.self, forKey: .accessToken)
        tokenType = TokenType(rawValue: try c.decodeIfPresent(String.self, forKey: .tokenType) ?? "Bearer")
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken)
        scope = try c.decodeIfPresent(String.self, forKey: .scope)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accessToken, forKey: .accessToken)
        try c.encode(tokenType.rawValue, forKey: .tokenType)
        try c.encodeIfPresent(expiresAt, forKey: .expiresAt)
        try c.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try c.encodeIfPresent(scope, forKey: .scope)
    }
}

/// Access tokens that refresh themselves with a refresh token.
///
/// It refreshes `skew` seconds (default 60) before `expiresAt`, and again when the server
/// answers 401. Concurrent requests share one refresh. Refresh tokens rotate: every new token
/// set goes to `onTokens`, so persist it there (keychain), or the next launch starts with a
/// spent refresh token.
public actor RefreshingCredential: CredentialProvider {
    public private(set) var tokens: TokenSet
    let auth: PortOSAuth
    let skew: Double
    let onTokens: (@Sendable (TokenSet) async -> Void)?
    private var refreshing: Task<TokenSet, any Error>?
    private var stale = false

    public init(auth: PortOSAuth, tokens: TokenSet, skew: Double = 60, onTokens: (@Sendable (TokenSet) async -> Void)? = nil) {
        self.auth = auth
        self.tokens = tokens
        self.skew = skew
        self.onTokens = onTokens
    }

    public func accessToken() async throws -> AccessToken {
        if !stale, let expiresAt = tokens.expiresAt, auth.clock.now() < expiresAt.addingTimeInterval(-skew) {
            return tokens.access
        }
        if !stale, tokens.expiresAt == nil { return tokens.access }
        return try await refresh().access
    }

    public func invalidate(_ token: AccessToken) async {
        if token.value == tokens.accessToken { stale = true }
    }

    /// Refreshes now (joining a refresh already running) and returns the new tokens.
    @discardableResult
    public func refresh() async throws -> TokenSet {
        if let refreshing { return try await refreshing.value }
        guard let refreshToken = tokens.refreshToken else {
            throw PortOSError.invalidArgument("the access token expired and there is no refresh token")
        }
        let auth = self.auth
        let task = Task { try await auth.refresh(refreshToken: refreshToken) }
        refreshing = task
        defer { refreshing = nil }
        var next = try await task.value
        if next.refreshToken == nil { next.refreshToken = refreshToken }
        tokens = next
        stale = false
        await onTokens?(next)
        return next
    }
}
