import Foundation

/// A product-level request such as `chat.fast` or `reasoning.deep`.
///
/// Features depend on tiers, never on model IDs. The routing table, which the
/// server can change without an App Store release, decides which model serves a tier.
public struct CapabilityTier: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// A server-assigned, stable identifier for one model binding (model + parameters + template).
///
/// Health (circuit breakers, quarantine) is tracked per binding, so "Opus with `speed: fast`"
/// can be disabled while "Opus without it" keeps serving traffic.
public struct BindingID: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Identifies one conversation, so the router can keep it on one model (prompt-cache affinity).
public struct SessionID: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public var description: String { rawValue }
}

/// A dotted numeric app version (`1.4`, `1.4.2`). Trailing zeros are ignored, so `1.4 == 1.4.0`.
public struct AppVersion: Comparable, Hashable, Sendable, Codable, CustomStringConvertible {
    /// Numeric components with trailing zeros removed (at least one component is kept).
    public let components: [Int]

    /// Parses up to four non-negative integer components. Returns `nil` for anything else.
    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var parsed: [Int] = []
        for part in parts {
            // Int(_:) returns nil on overflow, so oversized components cannot trap.
            guard part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber), let value = Int(part) else { return nil }
            parsed.append(value)
        }
        while parsed.count > 1, parsed.last == 0 { parsed.removeLast() }
        components = parsed
    }

    /// A version from numeric parts. Negative parts are clamped to zero, so this cannot fail.
    public init(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) {
        var parts = [max(0, major), max(0, minor), max(0, patch)]
        while parts.count > 1, parts.last == 0 { parts.removeLast() }
        components = parts
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let version = AppVersion(string) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid app version '\(string)'")
        }
        self = version
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public var description: String { components.map(String.init).joined(separator: ".") }
}
