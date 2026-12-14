import Foundation
import XCTest
@testable import PortOS

final class TransportTests: XCTestCase {
    let endpointPage = """
        {"results":[{"id":"ep-1","name":{"type":"plain","value":"Lamp"},"enablement":"ENABLED","etag":"e1","interfaces":[],"ownerId":"o","type":"LIGHT"}],
         "paginationContext":{"nextToken":"page-2"}}
        """
    let lastPage = """
        {"results":[{"id":"ep-2","name":{"type":"plain","value":"Fan"},"enablement":"ENABLED","etag":"e2","interfaces":[],"ownerId":"o","type":"LIGHT"}],
         "paginationContext":{}}
        """

    func testAuthHeaderAndUserAgent() async throws {
        let http = FakeHTTP([json(200, lastPage)])
        _ = try await client(http) { $0.userAgentSuffix = "my-app/2.0" }.api.endpoints.listEndpoints()
        let req = http.requests[0]
        XCTAssertEqual(req.header("Authorization"), "Bearer test-token")
        XCTAssertEqual(req.header("User-Agent"), "portos-swift/\(PortOSVersion.sdk) contract/\(PortOSContract.version) my-app/2.0")
        XCTAssertEqual(req.method, "GET")
        XCTAssertEqual(req.url.absoluteString, "https://api.test/endpoints")
    }

    func testPaginationFollowsNextToken() async throws {
        let http = FakeHTTP([json(200, endpointPage), json(200, lastPage)])
        let ids = try await client(http).api.endpoints.listEndpointsAll(.init(maxResults: 1)).collect().map(\.id)
        XCTAssertEqual(ids, ["ep-1", "ep-2"])
        XCTAssertEqual(http.requests.map(\.url.query), ["maxResults=1", "nextToken=page-2&maxResults=1"])
    }

    func testBodyPaginationPutsTokenInBody() async throws {
        let http = FakeHTTP([json(200, endpointPage), json(200, lastPage)])
        let found = try await client(http).endpoints.query(EndpointFilter(name: "Lamp", interfaces: "power"))
        XCTAssertEqual(found.map(\.id), ["ep-1", "ep-2"])
        XCTAssertEqual(try bodyJSON(http.requests[0]), [
            "query": ["and": [["match": ["key": "interfaces", "value": "power"]], ["match": ["key": "name", "value": "Lamp"]]]],
        ])
        XCTAssertEqual(try bodyJSON(http.requests[1])["paginationContext"]?["nextToken"], "page-2")
    }

    func testErrorDecoding() async throws {
        let http = FakeHTTP([json(404, #"{"code":"ENDPOINT_NOT_FOUND","family":"NOT_FOUND","message":"no such endpoint"}"#, headers: ["X-Request-ID": "req-123"])])
        do {
            _ = try await client(http).api.endpoints.getEndpoint(.init(id: "missing"))
            XCTFail("expected an error")
        } catch let e as APIError {
            XCTAssertEqual(e.status, 404)
            XCTAssertEqual(e.code, "ENDPOINT_NOT_FOUND")
            XCTAssertEqual(e.family, "NOT_FOUND")
            XCTAssertEqual(e.message, "no such endpoint")
            XCTAssertEqual(e.requestID, "req-123")
            XCTAssertEqual(e.operationID, "getEndpoint")
        }
    }

    func testNonPortOSErrorBody() {
        let e = APIError.from(HTTPResponse(statusCode: 502, body: Data("Bad Gateway".utf8)), operationID: "op")
        XCTAssertEqual(e.code, "HTTP_502")
        XCTAssertEqual(e.family, "UNKNOWN")
        XCTAssertEqual(e.message, "Bad Gateway")
    }

    func testRetriesHonourRetryAfterOnFakeClock() async throws {
        let clock = FakeClock()
        let http = FakeHTTP([
            json(429, "{}", headers: ["Retry-After": "2"]),
            json(503, "{}", headers: ["Retry-After": "7"]),
            json(200, lastPage),
        ])
        _ = try await client(http, clock: clock).api.endpoints.listEndpoints()
        XCTAssertEqual(http.requests.count, 3)
        XCTAssertEqual(clock.sleeps, [2, 7])
    }

    func testBackoffWithoutRetryAfterAndGivesUp() async throws {
        let clock = FakeClock()
        let http = FakeHTTP([json(503, #"{"code":"UNAVAILABLE","family":"UNAVAILABLE","message":"busy"}"#)])
        do {
            _ = try await client(http, clock: clock) { $0.retry.jitter = false }.api.endpoints.listEndpoints()
            XCTFail("expected an error")
        } catch let e as APIError {
            XCTAssertEqual(e.status, 503)
        }
        XCTAssertEqual(http.requests.count, 3)  // maxAttempts 3
        XCTAssertEqual(clock.sleeps, [0.5, 1.0])
    }

    func testRetryAfterBeyondCapIsNotWaited() async throws {
        let clock = FakeClock()
        let http = FakeHTTP([json(429, "{}", headers: ["Retry-After": "3600"])])
        await XCTAssertThrowsAsync(try await client(http, clock: clock).api.endpoints.listEndpoints())
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertEqual(clock.sleeps, [])
    }

    func testWritesWithoutKeyAreNotRetriedButKeyedWritesAre() async throws {
        let body = EndpointQueryRequest(query: Query())
        // endpointQuery is a POST the contract does not mark idempotent.
        let plain = FakeHTTP([json(503, "{}"), json(200, lastPage)])
        await XCTAssertThrowsAsync(try await client(plain).api.endpoints.endpointQuery(body))
        XCTAssertEqual(plain.requests.count, 1)

        let keyed = FakeHTTP([json(503, "{}"), json(200, lastPage)])
        _ = try await client(keyed).api.endpoints.endpointQuery(body, options: .init(idempotencyKey: "k-1"))
        XCTAssertEqual(keyed.requests.count, 2)
        XCTAssertEqual(keyed.requests.map { $0.header("Idempotency-Key") }, ["k-1", "k-1"])
    }

    func testAutomaticIdempotencyKeyIsKeptAcrossRetries() async throws {
        let http = FakeHTTP([json(429, "{}"), json(200, #"{"id":"s1","etag":"e","device_type":"LIGHT","name":{"type":"plain","value":"x"}}"#)])
        _ = try await client(http).simulators.create(UpsertSimulatorRequest(deviceType: "LIGHT", name: TypeValue(type: "plain", value: "x")))
        let keys = http.requests.map { $0.header("Idempotency-Key") }
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotNil(keys[0])
        XCTAssertEqual(keys[0], keys[1])
    }

    func testPerRequestRetryOverride() async throws {
        let http = FakeHTTP([json(503, "{}")])
        await XCTAssertThrowsAsync(try await client(http).api.endpoints.listEndpoints(options: .init(retry: .disabled)))
        XCTAssertEqual(http.requests.count, 1)
    }

    func testNetworkErrorsRetryForIdempotentRequests() async throws {
        let http = FakeHTTP { _, i in
            if i == 0 { throw URLError(.networkConnectionLost) }
            return json(200, #"{"results":[],"paginationContext":{}}"#)
        }
        _ = try await client(http).api.endpoints.listEndpoints()
        XCTAssertEqual(http.requests.count, 2)
    }

    func testTimeoutsMapToPortOSError() async throws {
        let http = FakeHTTP { _, _ in throw URLError(.timedOut) }
        do {
            _ = try await client(http) { $0.retry = .disabled }.api.endpoints.listEndpoints(options: .init(timeout: 3))
            XCTFail("expected an error")
        } catch PortOSError.timeout(let op, let seconds) {
            XCTAssertEqual(op, "listEndpoints")
            XCTAssertEqual(seconds, 3)
        }
        XCTAssertEqual(http.requests[0].timeout, 3)
    }

    func test401InvalidatesAndRetriesOnce() async throws {
        actor Tokens: CredentialProvider {
            var issued = 0
            var invalidated: [String] = []
            func accessToken() async throws -> AccessToken { issued += 1; return AccessToken("t\(issued)") }
            func invalidate(_ token: AccessToken) async { invalidated.append(token.value) }
        }
        let tokens = Tokens()
        let http = FakeHTTP([json(401, #"{"error":"invalid_token"}"#), json(200, lastPage)])
        _ = try await client(http, token: nil) { $0.credentials = tokens }.api.endpoints.listEndpoints()
        XCTAssertEqual(http.requests.map { $0.header("Authorization") }, ["Bearer t1", "Bearer t2"])
        let invalidated = await tokens.invalidated
        XCTAssertEqual(invalidated, ["t1"])

        let denied = FakeHTTP([json(401, #"{"error":"invalid_token"}"#)])
        await XCTAssertThrowsAsync(try await client(denied, token: nil) { $0.credentials = tokens }.api.endpoints.listEndpoints())
        XCTAssertEqual(denied.requests.count, 2)
    }

    func testDefaultAndPerRequestHeaders() async throws {
        let http = FakeHTTP([json(200, lastPage)])
        _ = try await client(http) { $0.defaultHeaders = ["X-App": "a", "X-Both": "default"] }
            .api.endpoints.listEndpoints(options: .init(headers: ["X-Both": "call"]))
        XCTAssertEqual(http.requests[0].header("X-App"), "a")
        XCTAssertEqual(http.requests[0].header("X-Both"), "call")
    }

    func testHooksRedactCredentials() async throws {
        let seen = Locked<[RequestInfo]>([])
        let responses = Locked<[ResponseInfo]>([])
        let http = FakeHTTP([json(200, lastPage, headers: ["X-Request-ID": "r-9"])])
        _ = try await client(http) {
            $0.hooks = PortOSHooks(onRequest: { info in seen.mutate { $0.append(info) } }, onResponse: { info in responses.mutate { $0.append(info) } })
        }.api.endpoints.listEndpoints()
        XCTAssertEqual(seen.value.first?.headers["Authorization"], "REDACTED")
        XCTAssertEqual(responses.value.first?.requestID, "r-9")
        XCTAssertEqual(PortOSHooks.redact(["dpop": "proof", "Accept": "x"]), ["dpop": "REDACTED", "Accept": "x"])
    }

    func testThrottleLimitsConcurrency() async throws {
        let gauge = Locked((now: 0, max: 0))
        let http = FakeHTTP { _, _ in
            gauge.mutate { $0.now += 1; $0.max = max($0.max, $0.now) }
            for _ in 0..<20 { await Task.yield() }
            gauge.mutate { $0.now -= 1 }
            return json(200, #"{"results":[],"paginationContext":{}}"#)
        }
        let c = client(http) { $0.throttle = ThrottlePolicy(maxConcurrentRequests: 2) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await c.api.endpoints.listEndpoints() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(http.requests.count, 8)
        XCTAssertLessThanOrEqual(gauge.value.max, 2)
        XCTAssertGreaterThanOrEqual(gauge.value.max, 1)
    }

    func testThrottleRateUsesClock() async throws {
        let clock = FakeClock()
        let http = FakeHTTP([json(200, #"{"results":[],"paginationContext":{}}"#)])
        let c = client(http, clock: clock) { $0.throttle = ThrottlePolicy(requestsPerSecond: 2) }
        for _ in 0..<3 { _ = try await c.api.endpoints.listEndpoints() }
        XCTAssertEqual(clock.sleeps, [0.5, 0.5])
    }

    func testPathParametersAreEncoded() async throws {
        let http = FakeHTTP([json(200, #"{"id":"a/b","etag":"e","device_type":"LIGHT","name":{"type":"plain","value":"x"}}"#)])
        _ = try await client(http).simulators.get("a/b c")
        XCTAssertTrue(http.requests[0].url.absoluteString.hasSuffix("/a%2Fb%20c"), http.requests[0].url.absoluteString)
    }

    func testRetryAfterHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        XCTAssertEqual(parseRetryAfter(f.string(from: now.addingTimeInterval(30)), now: now), 30)
        XCTAssertEqual(parseRetryAfter("5", now: now), 5)
        XCTAssertNil(parseRetryAfter("soon", now: now))
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return v }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

func XCTAssertThrowsAsync<T>(_ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}
