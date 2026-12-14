import Foundation

/// A query parameter of a generated operation. `nil` values are skipped; arrays repeat the key
/// (`explode`) or join with commas.
public struct QueryParam: Sendable {
    public let name: String
    public let value: (any Encodable & Sendable)?
    public let explode: Bool

    public init(_ name: String, _ value: (any Encodable & Sendable)?, explode: Bool = false) {
        self.name = name
        self.value = value
        self.explode = explode
    }
}

/// A request body: JSON, or an `application/x-www-form-urlencoded` form (OAuth endpoints).
public enum RequestBody: Sendable {
    case json(any Encodable & Sendable)
    case form(any Encodable & Sendable)
}

/// Whether an operation carries the caller's credentials.
public enum AuthMode: Sendable {
    case bearer
    case none
}

/// How a generated operation describes one HTTP request to the transport.
public struct RequestSpec: Sendable {
    public var operationID: String
    public var method: String
    /// The path template, e.g. `/{namespace}/{principalType}/{principalId}/subscriptions/{subscriptionId}`.
    public var path: String
    public var pathParams: [String: String]
    public var query: [QueryParam]
    /// Headers from operation parameters; nil values are skipped.
    public var headers: [String: String?]
    public var body: RequestBody?
    public var auth: AuthMode
    /// Idempotent requests are retried on network errors, timeouts and retryable statuses.
    public var idempotent: Bool

    public init(
        operationId: String, method: String, path: String, pathParams: [String: String] = [:],
        query: [QueryParam] = [], headers: [String: String?] = [:], body: RequestBody? = nil,
        auth: AuthMode = .bearer, idempotent: Bool
    ) {
        operationID = operationId
        self.method = method
        self.path = path
        self.pathParams = pathParams
        self.query = query
        self.headers = headers
        self.body = body
        self.auth = auth
        self.idempotent = idempotent
    }
}

/// Per-call options every generated method takes as its last argument.
public struct RequestOptions: Sendable {
    /// Per-attempt timeout in seconds; overrides the client default.
    public var timeout: Double?
    /// Extra headers for this call.
    public var headers: [String: String]
    /// Overrides the client's retry policy for this call.
    public var retry: RetryPolicy?
    /// `Idempotency-Key` for a write. When unset, the client sends a fresh UUID per call, kept
    /// across that call's retries.
    public var idempotencyKey: String?
    /// Receives the successful response (status, headers such as `ETag`, request id).
    public var onResponse: (@Sendable (HTTPResponse) -> Void)?

    public init(
        timeout: Double? = nil, headers: [String: String] = [:], retry: RetryPolicy? = nil,
        idempotencyKey: String? = nil, onResponse: (@Sendable (HTTPResponse) -> Void)? = nil
    ) {
        self.timeout = timeout
        self.headers = headers
        self.retry = retry
        self.idempotencyKey = idempotencyKey
        self.onResponse = onResponse
    }
}

/// What generated operation groups need: something that runs a ``RequestSpec``.
/// ``Transport`` is the implementation; tests can supply their own.
public protocol RequestExecutor: Sendable {
    func execute(_ spec: RequestSpec, options: RequestOptions) async throws -> HTTPResponse
}

extension RequestExecutor {
    /// Runs the request and decodes its JSON body.
    public func json<T: Decodable>(_ spec: RequestSpec, options: RequestOptions) async throws -> T {
        let res = try await execute(spec, options: options)
        do {
            return try JSONCoding.decoder.decode(T.self, from: res.body.isEmpty ? Data("null".utf8) : res.body)
        } catch {
            throw PortOSError.decoding(operationID: spec.operationID, underlying: error)
        }
    }

    /// Runs the request and returns its body as text.
    public func text(_ spec: RequestSpec, options: RequestOptions) async throws -> String {
        String(decoding: try await execute(spec, options: options).body, as: UTF8.self)
    }

    /// Runs the request and returns its raw body.
    public func data(_ spec: RequestSpec, options: RequestOptions) async throws -> Data {
        try await execute(spec, options: options).body
    }

    /// Runs the request and ignores its body.
    public func void(_ spec: RequestSpec, options: RequestOptions) async throws {
        _ = try await execute(spec, options: options)
    }
}
