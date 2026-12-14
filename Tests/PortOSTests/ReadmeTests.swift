// The "Testing your integration" snippet from README.md, kept compiling and passing here.
// Keep the two in sync (scripts/check-readme.sh compares them).
// README-SNIPPET-START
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
// README-SNIPPET-END
