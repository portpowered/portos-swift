import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// How a ``PortOSClient`` talks to Port OS. Every field has a default; set only what you need.
public struct PortOSConfiguration: Sendable {
    /// The API base URL. Default: the contract's first server.
    public var baseURL: URL
    /// Supplies the access token for each request (see ``CredentialProvider``). Nil sends none.
    public var credentials: (any CredentialProvider)?
    /// Signs DPoP proofs. Required when the access token is DPoP-bound (`token_type` `DPoP`).
    public var dpop: DPoP?
    /// Sends the HTTP requests. Default: ``URLSessionTransport`` on `URLSession.shared`.
    public var http: any HTTPTransport
    /// Per-attempt timeout in seconds.
    public var timeout: Double
    public var retry: RetryPolicy
    /// Client-side request limits; off by default.
    public var throttle: ThrottlePolicy
    /// Time for retries, token expiry and polling; inject a fake in tests.
    public var clock: any PortOSClock
    /// Appended to the User-Agent (`portos-swift/<v> contract/<cv> <suffix>`).
    public var userAgentSuffix: String?
    /// Headers sent with every request (per-call headers override them).
    public var defaultHeaders: [String: String]
    /// Request/response observers; credential headers are redacted.
    public var hooks: PortOSHooks
    /// Send a fresh `Idempotency-Key` with every POST, PUT, PATCH and DELETE that has none.
    public var automaticIdempotencyKeys: Bool
    /// The jitter source, a value in [0, 1). Replace it to make backoff deterministic in tests.
    public var random: @Sendable () -> Double

    public init(
        baseURL: URL = URL(string: PortOSContract.defaultBaseURL)!,
        credentials: (any CredentialProvider)? = nil,
        dpop: DPoP? = nil,
        http: any HTTPTransport = URLSessionTransport(),
        timeout: Double = 30,
        retry: RetryPolicy = .default,
        throttle: ThrottlePolicy = .off,
        clock: any PortOSClock = SystemClock(),
        userAgentSuffix: String? = nil,
        defaultHeaders: [String: String] = [:],
        hooks: PortOSHooks = PortOSHooks(),
        automaticIdempotencyKeys: Bool = true,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.baseURL = baseURL
        self.credentials = credentials
        self.dpop = dpop
        self.http = http
        self.timeout = timeout
        self.retry = retry
        self.throttle = throttle
        self.clock = clock
        self.userAgentSuffix = userAgentSuffix
        self.defaultHeaders = defaultHeaders
        self.hooks = hooks
        self.automaticIdempotencyKeys = automaticIdempotencyKeys
        self.random = random
    }

    /// The User-Agent the client sends.
    public var userAgent: String {
        guard let s = userAgentSuffix, !s.isEmpty else { return PortOSVersion.userAgent }
        return "\(PortOSVersion.userAgent) \(s)"
    }
}

/// Runs generated operations: builds the HTTP request, adds credentials (and DPoP proofs),
/// retries, throttles, reports to hooks and turns error responses into ``APIError``.
public final class Transport: RequestExecutor, Sendable {
    public let configuration: PortOSConfiguration
    private let throttle: Throttle?

    public init(_ configuration: PortOSConfiguration) {
        self.configuration = configuration
        throttle = configuration.throttle.isOff ? nil : Throttle(policy: configuration.throttle, clock: configuration.clock)
    }

    public func execute(_ spec: RequestSpec, options: RequestOptions) async throws -> HTTPResponse {
        let c = configuration
        let url = try buildURL(spec)
        var headers: [String: String] = ["Accept": "application/json"]
        for (k, v) in c.defaultHeaders { headers[k] = v }
        headers["User-Agent"] = c.userAgent
        headers["X-Portos-Client"] = c.userAgent
        var body: Data?
        switch spec.body {
        case .json(let value)?:
            body = try JSONCoding.encoder.encode(AnyEncodable(value))
            headers["Content-Type"] = "application/json"
        case .form(let value)?:
            body = Data(try FormEncoding.encode(value).utf8)
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        case nil:
            break
        }
        for (k, v) in spec.headers { if let v { headers[k] = v } }
        for (k, v) in options.headers { headers[k] = v }
        if let key = options.idempotencyKey { setHeader(&headers, "Idempotency-Key", key) }
        let explicitKey = header(headers, "Idempotency-Key") != nil
        if !explicitKey, c.automaticIdempotencyKeys, ["POST", "PUT", "PATCH", "DELETE"].contains(spec.method) {
            headers["Idempotency-Key"] = UUID().uuidString.lowercased()
        }
        let request = HTTPRequest(method: spec.method, url: url, headers: headers, body: body, timeout: options.timeout ?? c.timeout)
        return try await send(
            request, operationID: spec.operationID, auth: spec.auth == .bearer,
            retryable: spec.idempotent || explicitKey, policy: options.retry ?? c.retry, onResponse: options.onResponse)
    }

    /// Sends a request with retries, credentials and hooks. `retryable` says whether retrying the
    /// request is safe (idempotent or carrying an idempotency key); 429 is retried regardless.
    func send(
        _ base: HTTPRequest, operationID: String, auth: Bool, retryable: Bool, policy: RetryPolicy,
        onResponse: (@Sendable (HTTPResponse) -> Void)? = nil
    ) async throws -> HTTPResponse {
        let c = configuration
        var attempt = 0
        var retries = 0
        var reauthed = false
        var nonceRetried = false
        while true {
            attempt += 1
            try Task.checkCancellation()
            var req = base
            var token: AccessToken?
            if auth, let creds = c.credentials {
                let t = try await creds.accessToken()
                token = t
                try await authorize(&req, token: t)
            }
            let info = c.hooks.info(operationID, req, attempt: attempt)
            c.hooks.onRequest?(info)
            let started = c.clock.now()
            let result: Result<HTTPResponse, any Error>
            if let throttle { try await throttle.acquire() }
            do {
                result = .success(try await c.http.send(req))
            } catch {
                result = .failure(error)
            }
            if let throttle { await throttle.release() }
            let elapsed = c.clock.now().timeIntervalSince(started)

            switch result {
            case .failure(let error):
                c.hooks.onResponse?(ResponseInfo(request: info, statusCode: nil, requestID: nil, duration: elapsed, error: error))
                if error is CancellationError { throw error }
                let mapped = Self.mapNetworkError(error, operationID: operationID, timeout: req.timeout)
                if case .network(_, let u) = mapped, (u as? URLError)?.code == .cancelled { throw CancellationError() }
                guard policy.retryNetworkErrors, retryable, retries + 1 < policy.maxAttempts else { throw mapped }
                let wait = policy.backoff(retry: retries, random: c.random())
                c.hooks.onRetry?(info, wait, "network error")
                retries += 1
                try await c.clock.sleep(seconds: wait)
                continue
            case .success(let res):
                await c.dpop?.nonces.update(from: res, url: req.url)
                c.hooks.onResponse?(ResponseInfo(request: info, statusCode: res.statusCode, requestID: res.requestID, duration: elapsed, error: nil))
                if (200..<300).contains(res.statusCode) {
                    onResponse?(res)
                    return res
                }
                if res.statusCode == 401, auth, let creds = c.credentials {
                    // A DPoP nonce challenge: retry once with the server's nonce.
                    if !nonceRetried, c.dpop != nil, DPoP.isNonceChallenge(res) {
                        nonceRetried = true
                        continue
                    }
                    if !reauthed, let token {
                        reauthed = true
                        await creds.invalidate(token)
                        continue
                    }
                }
                if policy.retryableStatuses.contains(res.statusCode), retryable || res.statusCode == 429,
                    retries + 1 < policy.maxAttempts
                {
                    var wait = policy.backoff(retry: retries, random: c.random())
                    if policy.honorRetryAfter, let ra = parseRetryAfter(res.header("retry-after"), now: c.clock.now()) {
                        if ra > policy.maxRetryAfter { throw APIError.from(res, operationID: operationID) }
                        wait = ra
                    }
                    c.hooks.onRetry?(info, wait, "HTTP \(res.statusCode)")
                    retries += 1
                    try await c.clock.sleep(seconds: wait)
                    continue
                }
                throw APIError.from(res, operationID: operationID)
            }
        }
    }

    /// Sets the Authorization header (and a DPoP proof for DPoP-bound tokens).
    private func authorize(_ req: inout HTTPRequest, token: AccessToken) async throws {
        if token.tokenType.isDPoP {
            guard let dpop = configuration.dpop else { throw PortOSError.dpopKeyRequired }
            req.headers["Authorization"] = "DPoP \(token.value)"
            req.headers["DPoP"] = try await dpop.proof(method: req.method, url: req.url, accessToken: token.value)
        } else {
            req.headers["Authorization"] = "Bearer \(token.value)"
        }
    }

    static func mapNetworkError(_ error: any Error, operationID: String, timeout: Double?) -> PortOSError {
        if let e = error as? PortOSError { return e }
        if let u = error as? URLError, u.code == .timedOut {
            return .timeout(operationID: operationID, seconds: timeout ?? 0)
        }
        return .network(operationID: operationID, underlying: error)
    }

    /// The request URL: base URL + path with encoded path parameters + query.
    func buildURL(_ spec: RequestSpec) throws -> URL {
        var path = ""
        var rest = Substring(spec.path)
        while let open = rest.firstIndex(of: "{") {
            path += rest[..<open]
            guard let close = rest[open...].firstIndex(of: "}") else { break }
            let name = String(rest[rest.index(after: open)..<close])
            guard let value = spec.pathParams[name], !value.isEmpty else {
                throw PortOSError.missingPathParameter(operationID: spec.operationID, name: name)
            }
            path += value.addingPercentEncoding(withAllowedCharacters: .portosPathSegment) ?? value
            rest = rest[rest.index(after: close)...]
        }
        path += rest
        var base = configuration.baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        var query: [String] = []
        for p in spec.query {
            guard let v = p.value else { continue }
            let values = try FormEncoding.queryValues(v)
            if values.isEmpty { continue }
            if p.explode {
                for value in values { query.append("\(FormEncoding.escape(p.name))=\(FormEncoding.escape(value))") }
            } else {
                query.append("\(FormEncoding.escape(p.name))=\(values.map(FormEncoding.escape).joined(separator: ","))")
            }
        }
        let s = base + path + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
        guard let url = URL(string: s) else { throw PortOSError.invalidURL(s) }
        return url
    }
}

func header(_ headers: [String: String], _ name: String) -> String? {
    headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
}

func setHeader(_ headers: inout [String: String], _ name: String, _ value: String) {
    for k in headers.keys where k.caseInsensitiveCompare(name) == .orderedSame { headers.removeValue(forKey: k) }
    headers[name] = value
}

/// Wraps an existential so JSONEncoder can encode it at the top level.
struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}

extension CharacterSet {
    /// RFC 3986 unreserved characters: everything else in a path segment is percent-encoded.
    static let portosPathSegment = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

/// Query strings and `application/x-www-form-urlencoded` bodies.
enum FormEncoding {
    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .portosPathSegment) ?? s
    }

    /// The string forms of a query value: scalars give one, arrays one per element.
    static func queryValues(_ value: any Encodable) throws -> [String] {
        switch try JSONValue(encoding: value) {
        case .null: return []
        case .array(let a): return try a.flatMap { try queryValues($0) }
        case .string(let s): return [s]
        case .bool(let b): return [b ? "true" : "false"]
        case .number(let n): return [n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n)]
        case .object(let o): return [String(decoding: try JSONCoding.encoder.encode(JSONValue.object(o)), as: UTF8.self)]
        }
    }

    /// Encodes a flat object as a form body; nil members are skipped, arrays join with spaces.
    static func encode(_ value: any Encodable) throws -> String {
        guard case .object(let o) = try JSONValue(encoding: value) else {
            throw PortOSError.invalidArgument("a form body must encode as an object")
        }
        return try o.keys.sorted().compactMap { k -> String? in
            let vs = try queryValues(o[k]!)
            if vs.isEmpty { return nil }
            return "\(escape(k))=\(escape(vs.joined(separator: " ")))"
        }.joined(separator: "&")
    }
}
