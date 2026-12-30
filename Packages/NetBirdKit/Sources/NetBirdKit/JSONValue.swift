import Foundation

/// A server answer kept as it came, so saving an object sends back the fields the app does not know.
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public subscript(key: String) -> JSONValue? {
        guard case .object(let fields) = self else { return nil }
        return fields[key]
    }

    /// Reading recurses, and a few hundred levels overflow a background thread's stack.
    private static let maxDepth = 128

    public init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count <= Self.maxDepth else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Nested too deeply"))
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            // Before Double, which would round 9007199254740993.
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// Lenient reading: a value of the wrong type is nil, the same as a missing one.
extension JSONValue {
    /// For lists the server leaves out when they are empty.
    static func optionalList<T>(_ value: JSONValue?, _ read: (JSONValue) -> T?) -> [T]? {
        guard let value else { return [] }
        return value.list(read)
    }

    var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    var bool: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    var int: Int? {
        if case .int(let value) = self { Int(exactly: value) } else { nil }
    }

    var object: [String: JSONValue]? {
        if case .object(let value) = self { value } else { nil }
    }

    /// The server writes `null` for some empty lists.
    var array: [JSONValue]? {
        switch self {
        case .array(let value): value
        case .null: []
        default: nil
        }
    }

    /// All or nothing: a list with entries left out would pass for the whole one.
    func list<T>(_ read: (JSONValue) -> T?) -> [T]? {
        guard let entries = array else { return nil }
        let values = entries.compactMap(read)
        return values.count == entries.count ? values : nil
    }

    var strings: [String]? {
        list(\.string)
    }

    /// "0001-01-01T00:00:00Z" is how the server says never.
    var isNever: Bool { string?.hasPrefix("0001-01-01") == true }

    var date: Date? {
        guard let text = string, !isNever else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle()))
    }
}
