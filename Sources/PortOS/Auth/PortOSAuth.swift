import Foundation

/// A PKCE authorization request: open `url` in a browser (for example with
/// `ASWebAuthenticationSession`), then pass the callback URL to ``PortOSAuth/exchangeCode(callbackURL:request:)``.
/// Keep `state` and `codeVerifier` until then; never log the verifier.
public struct AuthorizationRequest: Sendable {
    public let url: URL
    public let state: String
    public let codeVerifier: String
    public let redirectURI: String

    /// The URL scheme of the redirect URI, for `ASWebAuthenticationSession(callbackURLScheme:)`.
    public var callbackURLScheme: String? { URL(string: redirectURI)?.scheme }
}

/// The device authorization a device-code flow shows the user (RFC 8628).
public struct DeviceAuthorization: Sendable {
    public let deviceCode: String
    /// The code the user types at `verificationURI`.
    public let userCode: String
    public let verificationURI: String
    /// The verification URL with the code filled in, when the server sent one (show it as a QR code).
    public let verificationURIComplete: String?
    /// Seconds until the codes expire.
    public let expiresIn: Double
    /// Seconds to wait between polls.
    public let interval: Double

    public init(deviceCode: String, userCode: String, verificationURI: String, verificationURIComplete: String? = nil, expiresIn: Double, interval: Double = 5) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.verificationURIComplete = verificationURIComplete
        self.expiresIn = expiresIn
        self.interval = interval
    }
}

/// OAuth 2 for Port OS: PKCE (authorization code), device code, refresh, client credentials and
/// revocation, all optionally DPoP-bound. Token calls go through the same ``HTTPTransport``,
/// clock and hooks as API calls. Nothing here shows UI.
public struct PortOSAuth: Sendable {
    public var clientID: String
    /// Only for confidential clients (sent as `client_secret_post`). Public and native apps have none.
    public var clientSecret: String?
    public var authorizationURL: URL
    public var tokenURL: URL
    public var revocationURL: URL
    public var deviceAuthorizationURL: URL
    /// The `resource` (RFC 8707) to request tokens for, sent on device and refresh requests when set.
    public var resource: String?
    /// Binds tokens to this key and signs proofs on token requests.
    public var dpop: DPoP?
    public var http: any HTTPTransport
    public var clock: any PortOSClock
    public var hooks: PortOSHooks
    public var userAgent: String

    public init(
        clientID: String,
        clientSecret: String? = nil,
        authorizationURL: URL = URL(string: PortOSContract.authorizationURL)!,
        tokenURL: URL = URL(string: PortOSContract.tokenURL)!,
        revocationURL: URL = URL(string: "https://auth.portoperatingsystem.com/auth/revoke")!,
        deviceAuthorizationURL: URL = URL(string: "https://auth.portoperatingsystem.com/auth/device-authorization")!,
        resource: String? = nil,
        dpop: DPoP? = nil,
        http: any HTTPTransport = URLSessionTransport(),
        clock: any PortOSClock = SystemClock(),
        hooks: PortOSHooks = PortOSHooks(),
        userAgent: String = PortOSVersion.userAgent
    ) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.revocationURL = revocationURL
        self.deviceAuthorizationURL = deviceAuthorizationURL
        self.resource = resource
        self.dpop = dpop
        self.http = http
        self.clock = clock
        self.hooks = hooks
        self.userAgent = userAgent
    }

    // MARK: PKCE

    /// Starts an authorization-code flow with PKCE (S256). Adds `dpop_jkt` when DPoP is set.
    public func createAuthorizationRequest(
        redirectURI: String, scopes: [String] = [], state: String? = nil, extraParameters: [String: String] = [:]
    ) -> AuthorizationRequest {
        let verifier = Self.makeCodeVerifier()
        let state = state ?? Base64URL.encode(secureRandomBytes(16))
        var c = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false)!
        var items = c.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: Self.codeChallenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        if !scopes.isEmpty { items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " "))) }
        if let resource { items.append(URLQueryItem(name: "resource", value: resource)) }
        if let dpop { items.append(URLQueryItem(name: "dpop_jkt", value: dpop.key.thumbprint)) }
        for (k, v) in extraParameters.sorted(by: { $0.key < $1.key }) { items.append(URLQueryItem(name: k, value: v)) }
        c.queryItems = items
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return AuthorizationRequest(url: c.url!, state: state, codeVerifier: verifier, redirectURI: redirectURI)
    }

    /// Reads the callback URL of an authorization request, checks `state` and returns the code.
    /// Throws ``APIError`` when the server sent `error=...`, and ``PortOSError/invalidArgument(_:)``
    /// on a state mismatch or a missing code.
    public static func authorizationCode(from callbackURL: URL, request: AuthorizationRequest) throws -> String {
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw APIError(
                status: 400, code: error, family: "AUTHENTICATION",
                message: value("error_description") ?? error, operationID: "oauth.authorize")
        }
        guard value("state") == request.state else {
            throw PortOSError.invalidArgument("the authorization response state does not match the request")
        }
        guard let code = value("code"), !code.isEmpty else {
            throw PortOSError.invalidArgument("the authorization response has no code")
        }
        return code
    }

    /// Finishes a PKCE flow from its callback URL: checks `state`, then exchanges the code.
    public func exchangeCode(callbackURL: URL, request: AuthorizationRequest) async throws -> TokenSet {
        let code = try Self.authorizationCode(from: callbackURL, request: request)
        return try await exchangeCode(code, state: request.state, expectedState: request.state, codeVerifier: request.codeVerifier, redirectURI: request.redirectURI)
    }

    /// Exchanges an authorization code. `state` (from the callback) must equal `expectedState`
    /// (from ``AuthorizationRequest``); pass both, or nil for both if you checked yourself.
    public func exchangeCode(
        _ code: String, state: String?, expectedState: String?, codeVerifier: String, redirectURI: String
    ) async throws -> TokenSet {
        guard state == expectedState else {
            throw PortOSError.invalidArgument("the authorization response state does not match the request")
        }
        return try await token([
            "grant_type": "authorization_code", "code": code, "code_verifier": codeVerifier, "redirect_uri": redirectURI,
        ], operationID: "oauth.token.authorization_code")
    }

    // MARK: Refresh, client credentials

    /// Exchanges a refresh token. The response usually carries a new refresh token (they rotate).
    public func refresh(refreshToken: String, scopes: [String] = []) async throws -> TokenSet {
        var form = ["grant_type": "refresh_token", "refresh_token": refreshToken]
        if !scopes.isEmpty { form["scope"] = scopes.joined(separator: " ") }
        if let resource { form["resource"] = resource }
        return try await token(form, operationID: "oauth.token.refresh_token")
    }

    /// The client-credentials grant, for confidential (server) clients.
    public func clientCredentials(scopes: [String] = []) async throws -> TokenSet {
        var form = ["grant_type": "client_credentials"]
        if !scopes.isEmpty { form["scope"] = scopes.joined(separator: " ") }
        if let resource { form["resource"] = resource }
        return try await token(form, operationID: "oauth.token.client_credentials")
    }

    // MARK: Device code (RFC 8628)

    /// Starts a device-code flow: show `userCode` and `verificationURI` to the user, then call
    /// ``pollDeviceToken(_:)``.
    public func startDeviceAuthorization(scopes: [String] = []) async throws -> DeviceAuthorization {
        var form = ["client_id": clientID]
        if !scopes.isEmpty { form["scope"] = scopes.joined(separator: " ") }
        if let resource { form["resource"] = resource }
        let json = try await post(deviceAuthorizationURL, form: form, operationID: "oauth.device_authorization")
        guard let deviceCode = json["device_code"]?.stringValue, let userCode = json["user_code"]?.stringValue,
            let uri = json["verification_uri"]?.stringValue ?? json["verification_url"]?.stringValue
        else {
            throw PortOSError.decoding(operationID: "oauth.device_authorization", underlying: PortOSError.invalidArgument("missing device_code, user_code or verification_uri"))
        }
        return DeviceAuthorization(
            deviceCode: deviceCode, userCode: userCode, verificationURI: uri,
            verificationURIComplete: json["verification_uri_complete"]?.stringValue,
            expiresIn: Self.seconds(json["expires_in"]) ?? 600, interval: Self.seconds(json["interval"]) ?? 5)
    }

    /// Polls until the user approves (returns the tokens), denies, or the code expires (throws
    /// ``APIError`` with code `access_denied` or `expired_token`). Waits `interval` seconds
    /// between polls on the configured clock and adds 5 s on every `slow_down`.
    public func pollDeviceToken(_ authorization: DeviceAuthorization) async throws -> TokenSet {
        var interval = max(1, authorization.interval)
        let deadline = clock.now().addingTimeInterval(authorization.expiresIn)
        while true {
            try await clock.sleep(seconds: interval)
            do {
                return try await token([
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code", "device_code": authorization.deviceCode,
                ], operationID: "oauth.token.device_code")
            } catch let e as APIError where e.code == "authorization_pending" || e.code == "slow_down" {
                if e.code == "slow_down" { interval += 5 }
                if clock.now() >= deadline {
                    throw APIError(status: e.status, code: "expired_token", family: "AUTHENTICATION", message: "the device code expired", operationID: e.operationID, requestID: e.requestID)
                }
            }
        }
    }

    // MARK: Revocation (RFC 7009)

    /// Revokes a token. `hint` is `refresh_token` or `access_token`. Revoking an unknown token succeeds.
    public func revoke(_ token: String, hint: String? = nil) async throws {
        var form = ["token": token]
        if let hint { form["token_type_hint"] = hint }
        _ = try await post(revocationURL, form: form, operationID: "oauth.revoke", expectJSON: false)
    }

    // MARK: Plumbing

    /// A token-endpoint request. Retries once when the server asks for a DPoP nonce.
    func token(_ form: [String: String], operationID: String) async throws -> TokenSet {
        let json = try await post(tokenURL, form: form, operationID: operationID)
        return try Self.tokenSet(json, now: clock.now(), operationID: operationID)
    }

    func post(_ url: URL, form: [String: String], operationID: String, expectJSON: Bool = true) async throws -> JSONValue {
        var form = form
        form["client_id"] = clientID
        if let clientSecret { form["client_secret"] = clientSecret }
        let body = form.keys.sorted().map { "\(FormEncoding.escape($0))=\(FormEncoding.escape(form[$0]!))" }.joined(separator: "&")
        var nonceRetried = false
        var attempt = 0
        while true {
            attempt += 1
            var req = HTTPRequest(
                method: "POST", url: url,
                headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json", "User-Agent": userAgent],
                body: Data(body.utf8), timeout: 30)
            if let dpop { req.headers["DPoP"] = try await dpop.proof(method: "POST", url: url) }
            let info = hooks.info(operationID, req, attempt: attempt)
            hooks.onRequest?(info)
            let started = clock.now()
            let res: HTTPResponse
            do {
                res = try await http.send(req)
            } catch {
                hooks.onResponse?(ResponseInfo(request: info, statusCode: nil, requestID: nil, duration: clock.now().timeIntervalSince(started), error: error))
                throw Transport.mapNetworkError(error, operationID: operationID, timeout: req.timeout)
            }
            hooks.onResponse?(ResponseInfo(request: info, statusCode: res.statusCode, requestID: res.requestID, duration: clock.now().timeIntervalSince(started), error: nil))
            await dpop?.nonces.update(from: res, url: url)
            if (200..<300).contains(res.statusCode) {
                if !expectJSON || res.body.isEmpty { return .null }
                do {
                    return try JSONCoding.decoder.decode(JSONValue.self, from: res.body)
                } catch {
                    throw PortOSError.decoding(operationID: operationID, underlying: error)
                }
            }
            let err = APIError.from(res, operationID: operationID)
            if !nonceRetried, dpop != nil, err.code == "use_dpop_nonce" || DPoP.isNonceChallenge(res) {
                nonceRetried = true
                continue
            }
            throw err
        }
    }

    static func tokenSet(_ json: JSONValue, now: Date, operationID: String) throws -> TokenSet {
        guard let access = json["access_token"]?.stringValue, !access.isEmpty else {
            throw PortOSError.decoding(operationID: operationID, underlying: PortOSError.invalidArgument("the token response has no access_token"))
        }
        return TokenSet(
            accessToken: access,
            tokenType: TokenType(rawValue: json["token_type"]?.stringValue ?? "Bearer"),
            expiresAt: seconds(json["expires_in"]).map { now.addingTimeInterval($0) },
            refreshToken: json["refresh_token"]?.stringValue,
            scope: json["scope"]?.stringValue)
    }

    /// A number of seconds sent as a number or a numeric string.
    static func seconds(_ v: JSONValue?) -> Double? {
        if let d = v?.doubleValue { return d }
        if let s = v?.stringValue { return Double(s) }
        return nil
    }

    /// A PKCE code verifier: 32 random bytes, base64url (43 characters).
    public static func makeCodeVerifier() -> String { Base64URL.encode(secureRandomBytes(32)) }

    /// The S256 code challenge: base64url(SHA-256(verifier)).
    public static func codeChallenge(for verifier: String) -> String {
        Base64URL.encode(SHA256Digest.hash(Data(verifier.utf8)))
    }
}
