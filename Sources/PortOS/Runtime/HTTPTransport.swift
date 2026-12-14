import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One HTTP request as the SDK sends it.
public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    /// Header names as the SDK sets them; compare case-insensitively.
    public var headers: [String: String]
    public var body: Data?
    /// Per-attempt timeout in seconds (`URLRequest.timeoutInterval` for ``URLSessionTransport``).
    public var timeout: Double?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil, timeout: Double? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    /// The value of a header, matched case-insensitively.
    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// One HTTP response.
public struct HTTPResponse: Sendable {
    public var statusCode: Int
    /// Header names lower-cased.
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        self.body = body
    }

    /// The value of a header, matched case-insensitively.
    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// The server's request id (`X-Request-ID`), for support requests and logs.
    public var requestID: String? { header("x-request-id") }

    /// The `ETag` header.
    public var etag: String? { header("etag") }
}

/// Sends HTTP requests. The default is ``URLSessionTransport``; inject your own (a fake in tests,
/// or a `URLSession` with a stub `URLProtocol`) through ``PortOSConfiguration/http``. API calls and
/// OAuth token calls both go through it.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// The default ``HTTPTransport``: a `URLSession` (`.shared` unless you pass one).
public struct URLSessionTransport: HTTPTransport, @unchecked Sendable {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// A transport on a new session with this configuration (for example one whose
    /// `protocolClasses` holds a stub `URLProtocol`).
    public init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var req = URLRequest(url: request.url)
        req.httpMethod = request.method
        for (k, v) in request.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = request.body
        if let t = request.timeout, t > 0 { req.timeoutInterval = t }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPResponse, Error>) in
                let task = session.dataTask(with: req) { data, response, error in
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(throwing: URLError(.badServerResponse))
                        return
                    }
                    var headers: [String: String] = [:]
                    for (k, v) in http.allHeaderFields {
                        headers[String(describing: k).lowercased()] = String(describing: v)
                    }
                    cont.resume(returning: HTTPResponse(statusCode: http.statusCode, headers: headers, body: data ?? Data()))
                }
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Holds a data task so cancellation can reach it.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func set(_ t: URLSessionDataTask) {
        lock.lock()
        task = t
        let c = cancelled
        lock.unlock()
        if c { t.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }
}
