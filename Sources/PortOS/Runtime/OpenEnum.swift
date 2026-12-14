import Foundation

/// A string enum that keeps values it does not know. Generated enums conform: compare with their
/// static members (`state == .on`), switch over them with a `default:` branch, or read `rawValue`.
/// An unknown value decodes and encodes unchanged.
public protocol OpenStringEnum: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible,
    ExpressibleByStringLiteral where RawValue == String
{
    init(rawValue: String)
}

extension OpenStringEnum {
    public init(stringLiteral value: String) { self.init(rawValue: value) }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// An integer enum that keeps values it does not know (see ``OpenStringEnum``).
public protocol OpenIntEnum: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible,
    ExpressibleByIntegerLiteral where RawValue == Int
{
    init(rawValue: Int)
}

extension OpenIntEnum {
    public init(integerLiteral value: Int) { self.init(rawValue: value) }
    public var description: String { String(rawValue) }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(Int.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// A heap box for a field that would otherwise make a struct contain itself (for example
/// `Query.not`). Generated code hides it behind a plain property; it encodes as its value.
public final class Indirect<Wrapped: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let wrapped: Wrapped

    public init(_ wrapped: Wrapped) { self.wrapped = wrapped }

    public required init(from decoder: Decoder) throws {
        wrapped = try Wrapped(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try wrapped.encode(to: encoder)
    }

    public static func == (lhs: Indirect, rhs: Indirect) -> Bool { lhs.wrapped == rhs.wrapped }
    public func hash(into hasher: inout Hasher) { hasher.combine(wrapped) }
}
