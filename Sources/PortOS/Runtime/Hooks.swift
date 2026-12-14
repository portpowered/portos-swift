import Foundation

/// What an observer sees of a request. Credential headers (`Authorization`, `DPoP`, `Cookie`) are
/// redacted and bodies are not included, so logging it never leaks a token.
public struct RequestInfo: Sendable {
    /// The operationId, or `oauth.token` / `oauth.revoke` / ... for auth calls.
    public let operationID: String
    public let method: String
    public let url: URL
    public let headers: [String: String]
    /// 1 for the first attempt.
    public let attempt: Int
}

/// What an observer sees of a response.
public struct ResponseInfo: Sendable {
    public let request: RequestInfo
    /// The status, or nil when the attempt failed without a response (see `error`).
    public let statusCode: Int?
    public let requestID: String?
    /// Seconds from sending to the response, measured with the configured clock.
    public let duration: Double
    public let error: (any Error)?
}

/// Observers for logging and metrics. They run inline: keep them fast.
public struct PortOSHooks: Sendable {
    public var onRequest: (@Sendable (RequestInfo) -> Void)?
    public var onResponse: (@Sendable (ResponseInfo) -> Void)?
    /// Called before the client waits to retry: the request, the seconds it will wait, and why.
    public var onRetry: (@Sendable (RequestInfo, Double, String) -> Void)?

    public init(
        onRequest: (@Sendable (RequestInfo) -> Void)? = nil,
        onResponse: (@Sendable (ResponseInfo) -> Void)? = nil,
        onRetry: (@Sendable (RequestInfo, Double, String) -> Void)? = nil
    ) {
        self.onRequest = onRequest
        self.onResponse = onResponse
        self.onRetry = onRetry
    }

    static let redacted: Set<String> = ["authorization", "dpop", "cookie", "set-cookie", "proxy-authorization"]

    /// A copy of the headers with credential values replaced by `REDACTED`.
    public static func redact(_ headers: [String: String]) -> [String: String] {
        var out = headers
        for (k, _) in headers where redacted.contains(k.lowercased()) { out[k] = "REDACTED" }
        return out
    }

    func info(_ op: String, _ req: HTTPRequest, attempt: Int) -> RequestInfo {
        RequestInfo(operationID: op, method: req.method, url: req.url, headers: Self.redact(req.headers), attempt: attempt)
    }
}
