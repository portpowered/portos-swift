import Foundation

/// The header of a capability message: which interface (namespace and version) and which message.
public struct CapabilityMessageHeader: Codable, Hashable, Sendable {
    public var namespace: String
    public var name: String
    public var version: String

    public init(namespace: String, name: String, version: String) {
        self.namespace = namespace
        self.name = name
        self.version = version
    }
}

/// A capability message ready for ``PortOSClient/control(_:_:options:)``, built by the generated
/// helpers such as `power.turnOff()` or `brightness.setBrightness(.init(brightness: 40))`.
public struct CapabilityMessage<Body: Encodable & Sendable>: Encodable, Sendable {
    public var header: CapabilityMessageHeader
    public var body: Body

    public init(namespace: String, name: String, version: String, body: Body) {
        header = CapabilityMessageHeader(namespace: namespace, name: name, version: version)
        self.body = body
    }

    /// The message as JSON (`{"header": {...}, "body": {...}}`).
    public func jsonValue() throws -> JSONValue { try JSONValue(encoding: self) }
}

/// One message of a capability interface and its direction: `in` (sent to the endpoint), `out`
/// (emitted by it) or `both`.
public struct CapabilityMessageInfo: Hashable, Sendable {
    public let name: String
    public let direction: String

    public init(name: String, direction: String) {
        self.name = name
        self.direction = direction
    }
}

/// What every generated capability interface (`power`, `brightness`, ...) describes.
public protocol CapabilityInterface: Sendable {
    var name: String { get }
    var version: String { get }
    var namespace: String { get }
    var messages: [CapabilityMessageInfo] { get }
}

/// A typed capability attribute, generated as `power.attributes.power`. Values are decoded into
/// the generated type; unknown enum values and extra fields pass through.
public struct CapabilityAttribute<Value: Decodable & Sendable>: Sendable {
    public let namespace: String
    public let name: String
    public let version: String

    public init(namespace: String, name: String, version: String) {
        self.namespace = namespace
        self.name = name
        self.version = version
    }

    /// Decodes an attribute value payload.
    public func decode(_ value: JSONValue) throws -> Value { try value.decode(as: Value.self) }
}
