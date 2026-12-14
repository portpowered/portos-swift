import Foundation
import PortOS
import XCTest

/// Compiles the README's authentication and configuration snippets (it does not run them).
final class DocSnippetTests: XCTestCase {
    struct Keychain {
        func accessToken() async throws -> String { "" }
        func save(_ tokens: TokenSet) throws {}
    }

    func snippets(token: String, savedTokens: TokenSet, keychain: Keychain) async throws {
        _ = PortOSClient(PortOSConfiguration(credentials: .token(token)))
        _ = PortOSClient(PortOSConfiguration(credentials: .provider { try await keychain.accessToken() }))

        let auth = PortOSAuth(clientID: "your-client-id")
        let credential = RefreshingCredential(auth: auth, tokens: savedTokens) { tokens in
            try? keychain.save(tokens)  // TokenSet is Codable
        }
        _ = PortOSClient(PortOSConfiguration(credentials: credential))

        let request = auth.createAuthorizationRequest(redirectURI: "com.example.app:/oauth", scopes: ["endpoint:read", "message:send"])
        _ = try await auth.exchangeCode(callbackURL: request.url, request: request)

        let device = try await auth.startDeviceAuthorization(scopes: ["endpoint:read"])
        print("Open \(device.verificationURI) and enter \(device.userCode)")
        let tokens = try await auth.pollDeviceToken(device)
        try await auth.revoke(tokens.refreshToken!, hint: "refresh_token")
        _ = try await auth.clientCredentials(scopes: ["endpoint:read"])

        #if canImport(CryptoKit)
        let dpop = DPoP()
        let dpopAuth = PortOSAuth(clientID: "your-client-id", dpop: dpop)
        let dpopTokens = try await dpopAuth.pollDeviceToken(try await dpopAuth.startDeviceAuthorization())
        _ = PortOSClient(PortOSConfiguration(credentials: RefreshingCredential(auth: dpopAuth, tokens: dpopTokens), dpop: dpop))
        #endif

        var config = PortOSConfiguration()
        config.baseURL = URL(string: "https://api.portoperatingsystem.com")!
        config.timeout = 30
        config.retry = RetryPolicy(maxAttempts: 3, initialBackoff: 0.5, maxBackoff: 8, multiplier: 2, jitter: true)
        config.throttle = ThrottlePolicy(maxConcurrentRequests: 4, requestsPerSecond: 10)
        config.userAgentSuffix = "my-app/1.2"
        config.defaultHeaders = ["Accept-Language": "en"]
        config.hooks = PortOSHooks(onResponse: { print($0.request.method, $0.request.url, $0.statusCode ?? 0, $0.requestID ?? "") })
        let client = PortOSClient(config)
        _ = try await client.api.endpoints.listEndpoints(.init(maxResults: 10), options: .init(retry: .disabled))
        _ = try await client.control("ep", brightness.setBrightness(.init(brightness: 40)), responseType: .fireForget)
    }

    func testSnippetsCompile() {}
}
