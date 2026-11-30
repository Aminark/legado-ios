import Foundation

public enum JSONValue: Codable, Hashable, Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public static func decode(data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public var stringValue: String {
        switch self {
        case .string(let value): return value
        case .number(let value):
            return value.rounded() == value ? String(format: "%.0f", value) : String(value)
        case .bool(let value): return String(value)
        case .null: return ""
        case .object, .array:
            guard let data = try? JSONEncoder().encode(self) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let value) = self else { return nil }
        return value[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard case .array(let value) = self else { return nil }
        let resolved = index >= 0 ? index : value.count + index
        guard value.indices.contains(resolved) else { return nil }
        return value[resolved]
    }
}

public extension JSONValue {
    var foundationObject: Any {
        switch self {
        case .object(let value): value.mapValues(\.foundationObject)
        case .array(let value): value.map(\.foundationObject)
        case .string(let value): value
        case .number(let value): value
        case .bool(let value): value
        case .null: NSNull()
        }
    }

    static func bridge(_ value: Any?) -> JSONValue {
        var visited = Set<ObjectIdentifier>()
        var remainingNodes = 100_000
        return bridge(value, depth: 0, visited: &visited, remainingNodes: &remainingNodes)
    }

    private static func bridge(
        _ value: Any?,
        depth: Int,
        visited: inout Set<ObjectIdentifier>,
        remainingNodes: inout Int
    ) -> JSONValue {
        guard let value, depth < 64, remainingNodes > 0 else { return .null }
        remainingNodes -= 1
        if value is NSNull { return .null }
        if let value = value as? JSONValue { return value }
        if let value = value as? String { return .string(value) }
        // NSNumber(0/1) also casts to Bool. Inspect its CF type first so
        // JavaScript page arithmetic and numeric IDs remain numbers.
        if let value = value as? NSNumber {
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return .bool(value.boolValue) }
            return .number(value.doubleValue)
        }
        // Check reference containers before Swift value bridging so cyclic
        // graphs produced by JavaScriptCore's JSValue.toObject() keep their
        // object identity and terminate on the first back-edge.
        if let dict = value as? NSDictionary {
            let id = ObjectIdentifier(dict)
            guard visited.insert(id).inserted else { return .null }
            defer { visited.remove(id) }
            var object: [String: JSONValue] = [:]
            object.reserveCapacity(dict.count)
            for (key, item) in dict {
                if remainingNodes <= 0 { break }
                object[String(describing: key)] = bridge(item, depth: depth + 1, visited: &visited, remainingNodes: &remainingNodes)
            }
            return .object(object)
        }
        if let array = value as? NSArray {
            let id = ObjectIdentifier(array)
            guard visited.insert(id).inserted else { return .null }
            defer { visited.remove(id) }
            var items: [JSONValue] = []
            items.reserveCapacity(min(array.count, remainingNodes))
            for item in array {
                if remainingNodes <= 0 { break }
                items.append(bridge(item, depth: depth + 1, visited: &visited, remainingNodes: &remainingNodes))
            }
            return .array(items)
        }
        if let value = value as? [Any] {
            var items: [JSONValue] = []
            items.reserveCapacity(min(value.count, remainingNodes))
            for item in value {
                if remainingNodes <= 0 { break }
                items.append(bridge(item, depth: depth + 1, visited: &visited, remainingNodes: &remainingNodes))
            }
            return .array(items)
        }
        if let value = value as? [String: Any] {
            var object: [String: JSONValue] = [:]
            object.reserveCapacity(value.count)
            for (key, item) in value {
                if remainingNodes <= 0 { break }
                object[key] = bridge(item, depth: depth + 1, visited: &visited, remainingNodes: &remainingNodes)
            }
            return .object(object)
        }
        return .string(String(describing: value))
    }
}
