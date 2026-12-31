import Foundation

/// Sendable JSON value used by provider DTOs instead of exposing `[String: Any]`.
public enum ClaudeProviderJSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case integer(Int)
    case double(Double)
    case string(String)
    case array([ClaudeProviderJSONValue])
    case object([String: ClaudeProviderJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ClaudeProviderJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: ClaudeProviderJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .integer(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    public init(any value: Any) throws {
        switch value {
        case _ as NSNull:
            self = .null
        // Swift's casts don't tell a Boolean from a number: Bool accepts 0 and 1, and Int accepts true
        // and false. The type ID does, so it decides first. The cast to Int comes before the Double,
        // because a Double can round integers above 2^53.
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if let exactInteger = number as? Int {
                self = .integer(exactInteger)
            } else {
                let double = number.doubleValue
                guard double.isFinite else {
                    throw JSONValueError.unsupportedValue(number.stringValue)
                }
                // Long decimal literals such as 2517682166713237.98 arrive as NSDecimalNumber, which the cast
                // to Int refuses even when the nearest Double is a whole number.
                if let exactInteger = Int(exactly: double) {
                    self = .integer(exactInteger)
                } else {
                    self = .double(double)
                }
            }
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            self = try .array(value.map { try ClaudeProviderJSONValue(any: $0) })
        case let value as [String: Any]:
            self = try .object(value.mapValues { try ClaudeProviderJSONValue(any: $0) })
        default:
            throw JSONValueError.unsupportedValue(String(describing: Swift.type(of: value)))
        }
    }

    public var stringValue: String? {
        if case let .string(value) = self {
            return value
        }
        return nil
    }

    public var objectValue: [String: ClaudeProviderJSONValue]? {
        if case let .object(value) = self {
            return value
        }
        return nil
    }

    public var arrayValue: [ClaudeProviderJSONValue]? {
        if case let .array(value) = self {
            return value
        }
        return nil
    }

    public func foundationObject() -> Any {
        switch self {
        case .null:
            NSNull()
        case let .bool(value):
            value
        case let .integer(value):
            value
        case let .double(value):
            value
        case let .string(value):
            value
        case let .array(value):
            value.map { $0.foundationObject() }
        case let .object(value):
            value.mapValues { $0.foundationObject() }
        }
    }

    public enum JSONValueError: Error, Equatable {
        case unsupportedValue(String)
    }
}
