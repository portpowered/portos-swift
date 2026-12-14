import Foundation
import XCTest
@testable import PortOS
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A URLProtocol that answers every request from a static handler, so the real
/// URLSessionTransport runs without a network.
final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    static let handler = Locked<Handler?>(nil)
    static let seen = Locked<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.mutate { $0.append(request) }
        let (status, headers, body) = Self.handler.value?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class URLProtocolTests: XCTestCase {
    func testURLSessionTransportWithStubProtocol() async throws {
        StubURLProtocol.seen.mutate { $0 = [] }
        StubURLProtocol.handler.mutate {
            $0 = { _ in (200, ["Content-Type": "application/json", "X-Request-ID": "r-1"], Data(#"{"results":[],"paginationContext":{}}"#.utf8)) }
        }
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [StubURLProtocol.self]
        let c = PortOSClient(PortOSConfiguration(
            baseURL: URL(string: "https://api.test")!, credentials: .token("stub-token"),
            http: URLSessionTransport(configuration: session)))
        let page = try await c.api.endpoints.listEndpoints(.init(maxResults: 5))
        XCTAssertEqual(page.results.count, 0)
        let req = try XCTUnwrap(StubURLProtocol.seen.value.first)
        XCTAssertEqual(req.url?.absoluteString, "https://api.test/endpoints?maxResults=5")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer stub-token")
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), PortOSVersion.userAgent)
    }
}
