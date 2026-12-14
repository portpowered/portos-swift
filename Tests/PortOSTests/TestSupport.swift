import Foundation
import XCTest
@testable import PortOS

/// A clock whose sleeps return at once and only move `now` forward, recording each duration.
final class FakeClock: PortOSClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var recorded: [Double] = []

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }

    func sleep(seconds: Double) async throws {
        try Task.checkCancellation()
        sync {
            recorded.append(seconds)
            current = current.addingTimeInterval(seconds)
        }
        await Task.yield()
    }

    func lockedRun<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    func advance(_ seconds: Double) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
    var sleeps: [Double] { lock.lock(); defer { lock.unlock() }; return recorded }
}

/// An HTTPTransport that records requests and answers from a handler.
final class FakeHTTP: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest, Int) async throws -> HTTPResponse
    private let lock = NSLock()
    private var log: [HTTPRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    /// Answers with these responses in order (the last one repeats).
    convenience init(_ responses: [HTTPResponse]) {
        self.init { _, i in responses[min(i, responses.count - 1)] }
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let i = sync {
            log.append(request)
            return log.count - 1
        }
        return try await handler(request, i)
    }

    func lockedRun<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var requests: [HTTPRequest] { lock.lock(); defer { lock.unlock() }; return log }
}

func json(_ status: Int, _ body: String, headers: [String: String] = [:]) -> HTTPResponse {
    var h = headers
    h["content-type"] = "application/json"
    return HTTPResponse(statusCode: status, headers: h, body: Data(body.utf8))
}

func bodyJSON(_ request: HTTPRequest) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: request.body ?? Data())
}

func form(_ request: HTTPRequest) -> [String: String] {
    let s = String(decoding: request.body ?? Data(), as: UTF8.self)
    var out: [String: String] = [:]
    for pair in s.split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
        out[kv[0]] = kv.count > 1 ? kv[1] : ""
    }
    return out
}

func client(_ http: FakeHTTP, clock: FakeClock = FakeClock(), token: String? = "test-token", configure: (inout PortOSConfiguration) -> Void = { _ in }) -> PortOSClient {
    var c = PortOSConfiguration(
        baseURL: URL(string: "https://api.test")!, credentials: token.map { StaticTokenCredential($0) }, http: http,
        clock: clock, random: { 0.5 })
    configure(&c)
    return PortOSClient(c)
}

/// Decodes a JWT segment.
func jwtPart(_ jwt: String, _ index: Int) throws -> JSONValue {
    let part = String(jwt.split(separator: ".")[index])
    return try JSONDecoder().decode(JSONValue.self, from: Base64URL.decode(part)!)
}

extension FakeClock {
    fileprivate func sync<T>(_ body: () -> T) -> T { lockedRun(body) }
}

extension FakeHTTP {
    fileprivate func sync<T>(_ body: () -> T) -> T { lockedRun(body) }
}
