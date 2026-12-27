public struct CurrentUser: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var permissions: Permissions { Permissions(raw: raw["permissions"]) }
}

public struct Permissions: Sendable {
    public enum Operation: String, Sendable {
        case create, read, update, delete
    }

    /// Nil when the server sent no permissions at all.
    private let modules: [String: JSONValue]?
    public let isRestricted: Bool

    init(raw: JSONValue?) {
        modules = raw?.object.map { $0["modules"]?.object ?? [:] }
        isRestricted = raw?["is_restricted"]?.bool ?? false
    }

    public func allows(_ op: Operation, _ module: String) -> Bool {
        guard let modules else { return op == .read }
        return modules[module]?[op.rawValue]?.bool == true
    }
}
