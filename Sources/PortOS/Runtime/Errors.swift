import Foundation

/// An API error response, decoded from the Port OS `Error` schema (`code`, `family`, `message`).
/// Branch on `code` or `family` (see the generated `ErrorCode` and `ErrorFamily`); show `message`.
public struct APIError: Error, Sendable, CustomStringConvertible {
    /// HTTP status.
    public let status: Int
    /// The specific failure, e.g. `NOT_FOUND`; `HTTP_<status>` when the body was not a Port OS error.
    public let code: String
    /// The broad class, e.g. `NOT_FOUND`, `AUTHENTICATION`; `UNKNOWN` when the body was not a Port OS error.
    public let family: String
    public let message: String
    /// Structured details, when the server sent them.
    public let details: JSONValue?
    /// Per-item failures of an atomic batch request, when the server sent them.
    public let errors: [JSONValue]?
    /// The operation that failed.
    public let operationID: String
    /// The server's `X-Request-ID`.
    public let requestID: String?
    /// The raw response body.
    public let body: Data
    /// The response headers (lower-cased names).
    public let headers: [String: String]

    public var description: String {
        var s = "\(operationID): \(status) \(code)/\(family): \(message)"
        if let requestID { s += " (request \(requestID))" }
        return s
    }

    public init(
        status: Int, code: String, family: String, message: String, details: JSONValue? = nil,
        errors: [JSONValue]? = nil, operationID: String, requestID: String? = nil, body: Data = Data(),
        headers: [String: String] = [:]
    ) {
        self.status = status
        self.code = code
        self.family = family
        self.message = message
        self.details = details
        self.errors = errors
        self.operationID = operationID
        self.requestID = requestID
        self.body = body
        self.headers = headers
    }

    /// Decodes an error response. Accepts the Port OS Error shape and OAuth `error` bodies.
    public static func from(_ response: HTTPResponse, operationID: String) -> APIError {
        let json = try? JSONCoding.decoder.decode(JSONValue.self, from: response.body)
        func str(_ key: String) -> String? {
            guard let s = json?[key]?.stringValue, !s.isEmpty else { return nil }
            return s
        }
        let oauth = str("error")
        let code = str("code") ?? oauth ?? "HTTP_\(response.statusCode)"
        let family = str("family") ?? (oauth != nil ? "AUTHENTICATION" : "UNKNOWN")
        let text = String(data: response.body, encoding: .utf8) ?? ""
        let message = str("message") ?? str("error_description")
            ?? (json == nil && !text.isEmpty && text.count < 300 ? text : "HTTP \(response.statusCode)")
        let details: JSONValue? = json?["details"].flatMap { $0.isObject ? $0 : nil }
        return APIError(
            status: response.statusCode, code: code, family: family, message: message, details: details,
            errors: json?["errors"]?.arrayValue, operationID: operationID, requestID: response.requestID,
            body: response.body, headers: response.headers)
    }
}

/// Errors the SDK raises itself (not API error responses).
public enum PortOSError: Error, Sendable, CustomStringConvertible {
    /// An attempt got no response within its timeout.
    case timeout(operationID: String, seconds: Double)
    /// The request could not be sent or the connection failed.
    case network(operationID: String, underlying: any Error)
    /// A successful response body could not be decoded into the expected type.
    case decoding(operationID: String, underlying: any Error)
    /// A required path parameter was empty.
    case missingPathParameter(operationID: String, name: String)
    /// The request URL could not be built.
    case invalidURL(String)
    /// A DPoP-bound token needs ``PortOSConfiguration/dpop``.
    case dpopKeyRequired
    /// Something the caller passed is not usable (the message says what).
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .timeout(let op, let s): return "\(op): no response within \(s) s"
        case .network(let op, let e): return "\(op): request failed: \(e)"
        case .decoding(let op, let e): return "\(op): could not decode the response: \(e)"
        case .missingPathParameter(let op, let n): return "\(op): missing path parameter \(n)"
        case .invalidURL(let u): return "invalid URL: \(u)"
        case .dpopKeyRequired: return "the access token is DPoP-bound: set PortOSConfiguration.dpop"
        case .invalidArgument(let m): return m
        }
    }
}
