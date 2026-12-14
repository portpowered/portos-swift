# PortOS for Swift

[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fportpowered%2Fportos-swift%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/portpowered/portos-swift)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fportpowered%2Fportos-swift%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/portpowered/portos-swift)

Swift SDK for the [Port OS](https://portoperatingsystem.com) API.

- Swift Package Manager, Swift 5.9+, no dependencies: Foundation `URLSession`, `async`/`await`, `Codable`, `Sendable`.
- macOS 13, iOS 16, tvOS 16, watchOS 9 and Linux.
- Generated from the Port OS contract by [`portos-sdkgen`](https://github.com/portpowered/portos-sdkgen), with a small
  hand-written runtime and wrapper.

## Install

In `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/portpowered/portos-swift.git", from: "0.1.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "PortOS", package: "portos-swift")]),
]
```

In Xcode: File > Add Package Dependencies, enter `https://github.com/portpowered/portos-swift.git`, and add the
`PortOS` library to your target.

## First call

```swift
import Foundation
import PortOS

let client = PortOSClient(token: ProcessInfo.processInfo.environment["PORTOS_ACCESS_TOKEN"] ?? "")
for try await endpoint in client.endpoints.list() {
    print(endpoint.id, endpoint.type, endpoint.name.value)
}
let lights = try await client.endpoints.query(EndpointFilter(name: "sdk-test-swift-lamp", interfaces: "power"))
if let lamp = lights.first {
    let request = try await client.control(ControlTarget(lamp), power.turnOff(), wait: true)
    print("turn-off:", request.status)
}
```

This is `Examples/Sources/quickstart`. `Examples/` also has `list-endpoints` and `control-simulator`
(`cd Examples && PORTOS_ACCESS_TOKEN=... swift run control-simulator`).

The client is named `PortOSClient` because the module is `PortOS`: a type with the module's name would make
`PortOS.X` ambiguous.

Every operation in the contract is also on `client.api.<group>.<operationId>(...)`, for example
`client.api.endpoints.listEndpoints(.init(maxResults: 10))`.

## Control

`control(target, message, responseType:, routeId:, wait:)` creates a durable message request
(`upsertMessageRequest`, `POST /message-requests`) and returns the `MessageRequest`.

- `responseType` can be `.sync`, `.fireForget` or `.auto`.
- `wait: true` returns only once the request is final (any status other than `QUEUED` and `IN_PROGRESS`).
- `waitForResult(requestOrID)` waits the same way for a request you already have.

Waiting uses the server's ETag long poll (`If-None-Match` plus `Prefer: wait=30` on `getMessageRequest`), not
client-side sleeps. Cancel the task to stop earlier. A final status says the delivery ran; read device state with
`readAttribute(endpointID, power.attributes.power)`, which asks the device for fresh values.

`client.simulators` creates, lists and deletes simulated devices. `simulators.delete` and `subscriptions.delete`
read the resource's current ETag for `If-Match` unless you pass `ifMatch:`.

## Authentication

Every authenticated request asks a `CredentialProvider` for an `AccessToken`. When the server answers 401, the
client tells the provider (`invalidate`) and retries the request once with a fresh token. Token requests use the
same `HTTPTransport`, clock and hooks as API calls.

**Static token** (scripts, tests):

```swift
let client = PortOSClient(PortOSConfiguration(credentials: .token(token)))
```

**Your own token source**, called before every request (cache inside it):

```swift
let client = PortOSClient(PortOSConfiguration(credentials: .provider { try await keychain.accessToken() }))
```

**Refresh tokens.** `RefreshingCredential` refreshes 60 s before `expires_in` runs out and after a 401. Concurrent
requests share one refresh. Refresh tokens rotate, so store every new set from `onTokens`:

```swift
let auth = PortOSAuth(clientID: "your-client-id")
let credential = RefreshingCredential(auth: auth, tokens: savedTokens) { tokens in
    try? keychain.save(tokens)  // TokenSet is Codable
}
let client = PortOSClient(PortOSConfiguration(credentials: credential))
```

**Sign in with PKCE** (authorization code, S256). The core shows no UI. Open the URL with
`ASWebAuthenticationSession` and hand back the callback URL:

```swift
let request = auth.createAuthorizationRequest(redirectURI: "com.example.app:/oauth", scopes: ["endpoint:read", "message:send"])
let session = ASWebAuthenticationSession(url: request.url, callbackURLScheme: request.callbackURLScheme) { url, error in
    guard let url else { return }
    Task { let tokens = try await auth.exchangeCode(callbackURL: url, request: request) }  // checks state
}
session.presentationContextProvider = self
session.start()
```

`exchangeCode(_:state:expectedState:codeVerifier:redirectURI:)` is the low-level form. Public clients send no
secret. Set `clientSecret` only for a confidential client.

**Device code** (TVs, CLIs, devices without a browser):

```swift
let device = try await auth.startDeviceAuthorization(scopes: ["endpoint:read"])
print("Open \(device.verificationURI) and enter \(device.userCode)")
let tokens = try await auth.pollDeviceToken(device)  // handles authorization_pending, slow_down, expired_token
```

**Revocation** (sign out):

```swift
try await auth.revoke(tokens.refreshToken!, hint: "refresh_token")
```

**Client credentials** (server-side confidential clients): `try await auth.clientCredentials(scopes: [...])`.

**DPoP** (RFC 9449) binds tokens to a key, so a stolen token cannot be used without it. Share one `DPoP` between
`PortOSAuth` and the client. It works with every flow above:

```swift
let dpop = DPoP()  // a new in-memory P-256 key (CryptoKit)
let auth = PortOSAuth(clientID: "your-client-id", dpop: dpop)
let tokens = try await auth.pollDeviceToken(try await auth.startDeviceAuthorization())  // token_type DPoP
let client = PortOSClient(PortOSConfiguration(
    credentials: RefreshingCredential(auth: auth, tokens: tokens), dpop: dpop))
```

- Token requests carry a proof.
- API requests send `Authorization: DPoP <token>` plus a `DPoP` proof with `htm`, `htu`, `iat`, `jti` and `ath`.
- `DPoP-Nonce` values are stored per server. The client retries once on `use_dpop_nonce`.
- To keep the key in the keychain or the Secure Enclave, implement `DPoPKey` (`algorithm`, `publicJWK`, `sign`), or
  pass `P256DPoPKey(privateKey:)`.

On Linux, CryptoKit is unavailable, so `P256DPoPKey` and `DPoP()` are missing. Supply your own `DPoPKey`, for
example one backed by swift-crypto in your app. Every other flow works on Linux.

The SDK never logs tokens, secrets, refresh tokens, DPoP keys or proofs. `AccessToken` and `TokenSet` print
redacted, and hooks see `Authorization` and `DPoP` as `REDACTED`.

## Configuration

```swift
var config = PortOSConfiguration()
config.baseURL = URL(string: "https://api.portoperatingsystem.com")!  // the default
config.timeout = 30                                                    // seconds per attempt
config.retry = RetryPolicy(maxAttempts: 3, initialBackoff: 0.5, maxBackoff: 8, multiplier: 2, jitter: true)
config.throttle = ThrottlePolicy(maxConcurrentRequests: 4, requestsPerSecond: 10)  // default: off
config.userAgentSuffix = "my-app/1.2"
config.defaultHeaders = ["Accept-Language": "en"]
config.hooks = PortOSHooks(onResponse: { print($0.request.method, $0.request.url, $0.statusCode ?? 0, $0.requestID ?? "") })
let client = PortOSClient(config)
```

**Retries.** Retryable statuses default to 429, 502, 503 and 504; network errors and timeouts also retry.
`Retry-After` (seconds or an HTTP date) is honoured up to 60 s; a longer value returns the error. Only idempotent
operations and requests that carry an `Idempotency-Key` are retried, except 429, which the server refused before
acting. Writes (POST, PUT, PATCH, DELETE) get a fresh `Idempotency-Key` that is kept across that call's retries.
`control` always sends one, so a retried command attaches to the same request and never runs twice.

**Per request**, every generated method takes `options: RequestOptions(timeout:headers:retry:idempotencyKey:onResponse:)`.
`onResponse` sees the status and headers (`ETag`, `X-Request-ID`). Use `retry: .disabled` to turn retries off.

**Errors.** Non-2xx responses throw `APIError`:

- `status`, `code`, `family` and `message`;
- `details` and `errors`;
- `operationID`, `requestID` (`X-Request-ID`) and the raw `body`.

`ErrorCode` and `ErrorFamily` list the known values; both stay open strings. The SDK's own failures are
`PortOSError`:

- `.timeout`, `.network` and `.decoding`;
- `.dpopKeyRequired`, `.missingPathParameter` and `.invalidArgument`.

## Testing your integration

Inject an `HTTPTransport` (or a `URLSession` with a stub `URLProtocol` through `URLSessionTransport(configuration:)`)
and a `PortOSClock`. Nothing goes to the network, and retries wait on your clock instead of sleeping. This test runs
in this repository's CI (`Tests/PortOSTests/ReadmeTests.swift`):

<!-- README-SNIPPET-START -->
```swift
import Foundation
import PortOS
import XCTest

/// Answers every request from a closure and records what was sent.
final class RecordingTransport: HTTPTransport, @unchecked Sendable {
    var requests: [HTTPRequest] = []
    let respond: (HTTPRequest, Int) -> HTTPResponse
    init(_ respond: @escaping (HTTPRequest, Int) -> HTTPResponse) { self.respond = respond }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return respond(request, requests.count - 1)
    }
}

/// A clock that never really sleeps; it records the waits instead.
final class InstantClock: PortOSClock, @unchecked Sendable {
    var waits: [Double] = []
    func now() -> Date { Date(timeIntervalSince1970: 0) }
    func sleep(seconds: Double) async throws { waits.append(seconds) }
}

final class LampControllerTests: XCTestCase {
    func testTurnsTheLampOffAndRetriesWhenBusy() async throws {
        let http = RecordingTransport { _, attempt in
            attempt == 0
                ? HTTPResponse(statusCode: 503, headers: ["Retry-After": "2"])
                : HTTPResponse(statusCode: 200, body: Data(#"""
                    {"id":"mr-1","status":"SUCCEEDED","deadline":"2030-01-01T00:00:00Z",
                     "errors":[],"results":[],"syncDeadlineSeconds":10}
                    """#.utf8))
        }
        let clock = InstantClock()
        let client = PortOSClient(PortOSConfiguration(
            baseURL: URL(string: "https://api.example.test")!,
            credentials: .token("test-token"), http: http, clock: clock))

        let result = try await client.control("lamp-1", power.turnOff())

        XCTAssertEqual(result.status, .succeeded)
        XCTAssertEqual(clock.waits, [2])  // honoured Retry-After without sleeping
        let sent = http.requests[1]
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/message-requests")
        XCTAssertEqual(sent.header("Authorization"), "Bearer test-token")
        XCTAssertEqual(sent.header("Idempotency-Key"), http.requests[0].header("Idempotency-Key"))
        let body = try JSONDecoder().decode(JSONValue.self, from: sent.body!)
        XCTAssertEqual(body["target"]?["id"], "lamp-1")
        XCTAssertEqual(body["message"]?["header"]?["name"], "turn-off")
    }
}
```
<!-- README-SNIPPET-END -->

## Capabilities

Capability helpers are generated per interface, with one builder for each message the interface accepts.

- `power.turnOff()` returns a `CapabilityMessage` with header `{namespace, name: "turn-off", version: "1.0"}` and an
  empty body.
- `brightness.setBrightness(.init(brightness: 40))` takes the message's generated body type.
- `power.attributes.power` decodes the `power` attribute: `try client.readAttribute(endpoint, power.attributes.power)`.
- When an interface has several versions, the bare name points to the newest. Older versions are `<name>V1_0`.
- `PortOSCapabilities.all["power@1.0"]` looks up an interface by name and version.

## Naming rules

- Schemas become `Codable`, `Hashable`, `Sendable` structs. A schema name that is not an identifier is PascalCased.
  Properties are lowerCamelCase, and each maps to its wire name through `CodingKeys`.
- Enums are open: they are structs with static members (`MessageRequestStatus.succeeded`) and `knownValues`. An
  unknown value decodes, compares and encodes unchanged. Switch over them with a `default:` branch.
- Unions are enums with one case per variant plus `.unknown(JSONValue)`, which keeps an unknown variant
  byte-for-byte.
- A schema whose name clashes with a Swift, Foundation or SDK type gets a `Model` suffix: `Error` becomes
  `ErrorModel`.
- A reserved word is escaped with backticks, or gets a trailing `_` where Swift does not allow backticks.
- Schemaless fields are `JSONValue`.

## Develop

```sh
swift build && swift test           # unit tests; live tests skip without PORTOS_ACCESS_TOKEN
scripts/generate.sh                 # regenerate Sources/PortOS/Generated from contract.json's pins
PORTOS_ACCESS_TOKEN=... swift test --filter LiveTests   # reads, plus a simulator it creates and deletes
```

Never edit `Sources/PortOS/Generated/` by hand. See [RELEASING.md](RELEASING.md) for releases and contract updates.

## License

Apache-2.0
