import Foundation
import XCTest
@testable import PortOS

/// A DPoP key that signs with a fixed fake signature, for checking proof structure on every platform.
struct FakeDPoPKey: DPoPKey {
    var algorithm: String { "ES256" }
    var publicJWK: [String: String] { ["kty": "EC", "crv": "P-256", "x": "eHg", "y": "eXk"] }
    func sign(_ signingInput: Data) async throws -> Data { Data(repeating: 7, count: 64) }
}

final class AuthTests: XCTestCase {
    let tokenJSON = #"{"access_token":"at-1","token_type":"Bearer","expires_in":"3600","refresh_token":"rt-2","scope":"endpoint:read"}"#

    func auth(_ http: FakeHTTP, clock: FakeClock = FakeClock(), dpop: DPoP? = nil, resource: String? = nil) -> PortOSAuth {
        PortOSAuth(
            clientID: "client-1", authorizationURL: URL(string: "https://auth.test/oauth/authorize")!,
            tokenURL: URL(string: "https://auth.test/auth/token")!, revocationURL: URL(string: "https://auth.test/auth/revoke")!,
            deviceAuthorizationURL: URL(string: "https://auth.test/auth/device-authorization")!, resource: resource, dpop: dpop,
            http: http, clock: clock)
    }

    func testSHA256Vectors() {
        func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(SHA256Digest.hash(Data("abc".utf8))), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(hex(SHA256Digest.hash(Data())), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let long = Data(String(repeating: "a", count: 1000).utf8)
        XCTAssertEqual(hex(SHA256Digest.hash(long)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testPKCEChallengeIsS256OfVerifier() {
        // RFC 7636 appendix B.
        XCTAssertEqual(PortOSAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testAuthorizationRequest() throws {
        let req = auth(FakeHTTP([])).createAuthorizationRequest(redirectURI: "com.example.app:/oauth", scopes: ["endpoint:read", "message:send"])
        let items = URLComponents(url: req.url, resolvingAgainstBaseURL: false)!.queryItems!
        func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
        XCTAssertEqual(req.url.host, "auth.test")
        XCTAssertEqual(q("response_type"), "code")
        XCTAssertEqual(q("client_id"), "client-1")
        XCTAssertEqual(q("redirect_uri"), "com.example.app:/oauth")
        XCTAssertEqual(q("code_challenge_method"), "S256")
        XCTAssertEqual(q("code_challenge"), PortOSAuth.codeChallenge(for: req.codeVerifier))
        XCTAssertEqual(q("state"), req.state)
        XCTAssertEqual(q("scope"), "endpoint:read message:send")
        XCTAssertNil(q("client_secret"))
        XCTAssertEqual(req.codeVerifier.count, 43)
        XCTAssertEqual(req.callbackURLScheme, "com.example.app")
    }

    func testCallbackStateCheck() throws {
        let req = auth(FakeHTTP([])).createAuthorizationRequest(redirectURI: "app:/cb", state: "s-1")
        XCTAssertEqual(try PortOSAuth.authorizationCode(from: URL(string: "app:/cb?code=c-1&state=s-1")!, request: req), "c-1")
        XCTAssertThrowsError(try PortOSAuth.authorizationCode(from: URL(string: "app:/cb?code=c-1&state=forged")!, request: req))
        XCTAssertThrowsError(try PortOSAuth.authorizationCode(from: URL(string: "app:/cb?error=access_denied&state=s-1")!, request: req)) {
            XCTAssertEqual(($0 as? APIError)?.code, "access_denied")
        }
    }

    func testCodeExchangeBody() async throws {
        let clock = FakeClock()
        let http = FakeHTTP([json(200, tokenJSON)])
        let a = auth(http, clock: clock)
        let req = a.createAuthorizationRequest(redirectURI: "app:/cb", state: "s-1")
        let tokens = try await a.exchangeCode(callbackURL: URL(string: "app:/cb?code=code-1&state=s-1")!, request: req)
        let sent = http.requests[0]
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.absoluteString, "https://auth.test/auth/token")
        XCTAssertEqual(sent.header("Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(form(sent), [
            "grant_type": "authorization_code", "code": "code-1", "code_verifier": req.codeVerifier,
            "redirect_uri": "app:/cb", "client_id": "client-1",
        ])
        XCTAssertEqual(tokens.accessToken, "at-1")
        XCTAssertEqual(tokens.refreshToken, "rt-2")
        XCTAssertEqual(tokens.expiresAt, clock.now().addingTimeInterval(3600))
        XCTAssertFalse(tokens.description.contains("rt-2"))
        do {
            _ = try await a.exchangeCode("c", state: "other", expectedState: "s-1", codeVerifier: "v", redirectURI: "app:/cb")
            XCTFail("expected a state mismatch")
        } catch PortOSError.invalidArgument {}
        XCTAssertEqual(http.requests.count, 1)
    }

    func testRefreshIsSingleFlightAndRotates() async throws {
        let clock = FakeClock()
        let http = FakeHTTP { req, i in
            if req.url.path == "/auth/token" {
                for _ in 0..<10 { await Task.yield() }
                return json(200, #"{"access_token":"at-new","token_type":"Bearer","expires_in":3600,"refresh_token":"rt-rotated"}"#)
            }
            return json(200, #"{"results":[],"paginationContext":{}}"#)
        }
        let rotated = Locked<[String]>([])
        let credential = RefreshingCredential(
            auth: auth(http, clock: clock),
            tokens: TokenSet(accessToken: "at-old", expiresAt: clock.now().addingTimeInterval(30), refreshToken: "rt-1"),
            onTokens: { t in rotated.mutate { $0.append(t.refreshToken ?? "") } })
        let c = client(http, clock: clock, token: nil) { $0.credentials = credential }
        // 30 s left is inside the 60 s skew: the first requests refresh, together.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 { group.addTask { _ = try await c.api.endpoints.listEndpoints() } }
            try await group.waitForAll()
        }
        let tokenCalls = http.requests.filter { $0.url.path == "/auth/token" }
        XCTAssertEqual(tokenCalls.count, 1)
        XCTAssertEqual(form(tokenCalls[0])["grant_type"], "refresh_token")
        XCTAssertEqual(form(tokenCalls[0])["refresh_token"], "rt-1")
        XCTAssertEqual(rotated.value, ["rt-rotated"])
        let api = http.requests.filter { $0.url.path == "/endpoints" }
        XCTAssertEqual(Set(api.map { $0.header("Authorization") }), ["Bearer at-new"])
        let current = await credential.tokens
        XCTAssertEqual(current.refreshToken, "rt-rotated")

        // Valid beyond the skew: no refresh.
        clock.advance(60)
        _ = try await c.api.endpoints.listEndpoints()
        XCTAssertEqual(http.requests.filter { $0.url.path == "/auth/token" }.count, 1)
    }

    func testTokenRequestsGoThroughTheInjectedTransport() async throws {
        let http = FakeHTTP { req, _ in
            req.url.host == "auth.test"
                ? json(200, #"{"access_token":"at-2","token_type":"Bearer","expires_in":3600}"#)
                : json(200, #"{"results":[],"paginationContext":{}}"#)
        }
        let seen = Locked<[String]>([])
        let clock = FakeClock()
        var a = auth(http, clock: clock)
        a.hooks = PortOSHooks(onRequest: { info in seen.mutate { $0.append(info.operationID) } })
        let credential = RefreshingCredential(auth: a, tokens: TokenSet(accessToken: "expired", expiresAt: clock.now(), refreshToken: "rt"))
        _ = try await client(http, clock: clock, token: nil) { $0.credentials = credential }.api.endpoints.listEndpoints()
        XCTAssertEqual(http.requests.map { $0.url.host! }, ["auth.test", "api.test"])
        XCTAssertEqual(seen.value, ["oauth.token.refresh_token"])
    }

    func testDevicePollingHandlesPendingSlowDownAndExpiry() async throws {
        let clock = FakeClock()
        let http = FakeHTTP([
            json(200, #"{"device_code":"dc","user_code":"ABCD-EFGH","verification_uri":"https://auth.test/device","expires_in":"600","interval":5}"#),
            json(400, #"{"error":"authorization_pending"}"#),
            json(400, #"{"error":"slow_down"}"#),
            json(400, #"{"error":"authorization_pending"}"#),
            json(200, tokenJSON),
        ])
        let a = auth(http, clock: clock, resource: "https://api.test")
        let device = try await a.startDeviceAuthorization(scopes: ["endpoint:read"])
        XCTAssertEqual(device.userCode, "ABCD-EFGH")
        XCTAssertEqual(form(http.requests[0]), ["client_id": "client-1", "scope": "endpoint:read", "resource": "https://api.test"])
        let tokens = try await a.pollDeviceToken(device)
        XCTAssertEqual(tokens.accessToken, "at-1")
        XCTAssertEqual(clock.sleeps, [5, 5, 10, 10])
        XCTAssertEqual(form(http.requests[1])["grant_type"], "urn:ietf:params:oauth:grant-type:device_code")
        XCTAssertEqual(form(http.requests[1])["device_code"], "dc")

        let expired = FakeHTTP([json(400, #"{"error":"expired_token","error_description":"gone"}"#)])
        do {
            _ = try await auth(expired, clock: clock).pollDeviceToken(device)
            XCTFail("expected expiry")
        } catch let e as APIError {
            XCTAssertEqual(e.code, "expired_token")
            XCTAssertEqual(e.family, "AUTHENTICATION")
        }
    }

    func testRevocation() async throws {
        let http = FakeHTTP([HTTPResponse(statusCode: 200)])
        try await auth(http).revoke("rt-1", hint: "refresh_token")
        XCTAssertEqual(http.requests[0].url.path, "/auth/revoke")
        XCTAssertEqual(form(http.requests[0]), ["token": "rt-1", "token_type_hint": "refresh_token", "client_id": "client-1"])
    }

    func testDPoPProofClaims() async throws {
        let clock = FakeClock()
        let dpop = DPoP(key: FakeDPoPKey(), clock: clock, jti: { "jti-1" })
        let proof = try await dpop.proof(method: "post", url: URL(string: "https://api.test/message-requests?x=1#frag")!, accessToken: "at-1")
        let header = try jwtPart(proof, 0)
        let claims = try jwtPart(proof, 1)
        XCTAssertEqual(header["typ"], "dpop+jwt")
        XCTAssertEqual(header["alg"], "ES256")
        XCTAssertEqual(header["jwk"], ["kty": "EC", "crv": "P-256", "x": "eHg", "y": "eXk"])
        XCTAssertEqual(claims["htm"], "POST")
        XCTAssertEqual(claims["htu"], "https://api.test/message-requests")
        XCTAssertEqual(claims["jti"], "jti-1")
        XCTAssertEqual(claims["iat"]?.doubleValue, clock.now().timeIntervalSince1970)
        XCTAssertEqual(claims["ath"]?.stringValue, Base64URL.encode(SHA256Digest.hash(Data("at-1".utf8))))
        XCTAssertNil(claims["nonce"])
    }

    func testDPoPResourceRequestsAndNonceRetry() async throws {
        let http = FakeHTTP { req, i in
            if i == 0 {
                return HTTPResponse(statusCode: 401, headers: ["WWW-Authenticate": #"DPoP error="use_dpop_nonce""#, "DPoP-Nonce": "n-1"])
            }
            return json(200, #"{"results":[],"paginationContext":{}}"#)
        }
        let dpop = DPoP(key: FakeDPoPKey(), clock: FakeClock())
        _ = try await client(http, token: nil) {
            $0.credentials = StaticTokenCredential("at-d", tokenType: .dpop)
            $0.dpop = dpop
        }.api.endpoints.listEndpoints()
        XCTAssertEqual(http.requests.count, 2)
        XCTAssertEqual(http.requests[0].header("Authorization"), "DPoP at-d")
        XCTAssertNil(try jwtPart(http.requests[0].header("DPoP")!, 1)["nonce"])
        XCTAssertEqual(try jwtPart(http.requests[1].header("DPoP")!, 1)["nonce"], "n-1")
        XCTAssertNotNil(try jwtPart(http.requests[1].header("DPoP")!, 1)["ath"])
    }

    func testDPoPTokenEndpointNonceRetry() async throws {
        let http = FakeHTTP([
            json(400, #"{"error":"use_dpop_nonce","error_description":"nonce required"}"#, headers: ["DPoP-Nonce": "n-2"]),
            json(200, #"{"access_token":"at-d","token_type":"DPoP","expires_in":60}"#),
        ])
        let a = auth(http, dpop: DPoP(key: FakeDPoPKey(), clock: FakeClock()))
        let tokens = try await a.refresh(refreshToken: "rt")
        XCTAssertEqual(tokens.tokenType, .dpop)
        XCTAssertTrue(tokens.tokenType.isDPoP)
        XCTAssertEqual(http.requests.count, 2)
        let first = try jwtPart(http.requests[0].header("DPoP")!, 1)
        XCTAssertNil(first["ath"])
        XCTAssertNil(first["nonce"])
        XCTAssertEqual(try jwtPart(http.requests[1].header("DPoP")!, 1)["nonce"], "n-2")
        XCTAssertEqual(first["htu"], "https://auth.test/auth/token")
    }

    func testDPoPBoundTokenWithoutKeyFails() async throws {
        let http = FakeHTTP([json(200, "{}")])
        do {
            _ = try await client(http, token: nil) { $0.credentials = StaticTokenCredential("x", tokenType: .dpop) }.api.endpoints.listEndpoints()
            XCTFail("expected an error")
        } catch PortOSError.dpopKeyRequired {}
        XCTAssertEqual(http.requests.count, 0)
    }

    func testThumbprintRFC7638() {
        // RFC 7638 section 3.1 uses an RSA key; this checks the EC member order instead.
        struct K: DPoPKey {
            var algorithm: String { "ES256" }
            var publicJWK: [String: String] { ["y": "Y", "x": "X", "kty": "EC", "crv": "P-256"] }
            func sign(_ signingInput: Data) async throws -> Data { Data() }
        }
        XCTAssertEqual(K().thumbprint, Base64URL.encode(SHA256Digest.hash(Data(#"{"crv":"P-256","kty":"EC","x":"X","y":"Y"}"#.utf8))))
    }

    #if canImport(CryptoKit)
    func testP256ProofVerifiesWithItsPublicJWK() async throws {
        let dpop = DPoP()
        let proof = try await dpop.proof(method: "GET", url: URL(string: "https://api.test/endpoints")!, accessToken: "at")
        let parts = proof.split(separator: ".").map(String.init)
        let jwk = try jwtPart(proof, 0)["jwk"]!
        let x = Base64URL.decode(jwk["x"]!.stringValue!)!
        let y = Base64URL.decode(jwk["y"]!.stringValue!)!
        let publicKey = try P256.Signing.PublicKey(rawRepresentation: x + y)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: Base64URL.decode(parts[2])!)
        XCTAssertTrue(publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
        XCTAssertFalse(publicKey.isValidSignature(signature, for: Data("tampered".utf8)))
    }
    #endif
}

#if canImport(CryptoKit)
import CryptoKit
#endif
