public struct FieldConflict: Equatable, Sendable {
    public let field: String
    public let mine, theirs: JSONValue?

    public init(field: String, mine: JSONValue?, theirs: JSONValue?) {
        self.field = field
        self.mine = mine
        self.theirs = theirs
    }
}

public enum MergeResult: Equatable, Sendable {
    case ready(JSONValue)
    case conflict([FieldConflict])
}

public enum ObjectMerge {
    /// Puts the edits on top of `current`, unless one of the edited fields changed since `original` was loaded.
    /// A field edited back to its original value is no edit. Null and a missing field count as the same.
    public static func apply(edits: [String: JSONValue], original: JSONValue, current: JSONValue) -> MergeResult {
        let changes = changes(in: edits, from: original).sorted { $0.key < $1.key }
        guard var fields = current.object else {
            // Nothing to put the edits on, so none of them may pass for done.
            return .conflict(changes.map { FieldConflict(field: $0.key, mine: $0.value, theirs: nil) })
        }
        var conflicts: [FieldConflict] = []
        for (field, mine) in changes {
            let theirs = current[field]
            if isSame(mine, theirs, in: field) { continue }
            if isSame(original[field], theirs, in: field) {
                fields[field] = mine
            } else {
                conflicts.append(FieldConflict(field: field, mine: mine, theirs: theirs))
            }
        }
        return conflicts.isEmpty ? .ready(.object(fields)) : .conflict(conflicts)
    }

    static func changes(in edits: [String: JSONValue], from original: JSONValue) -> [String: JSONValue] {
        edits.filter { !isSame($0.value, original[$0.key], in: $0.key) }
    }

    /// Lists that only say what belongs to something: a group's `peers` and `resources`, the `auto_groups`
    /// of users and setup keys, and the `source_posture_checks` of a policy, which all have to pass.
    /// Every other list keeps its order, it may mean something.
    private static let memberships: Set<String> = ["peers", "resources", "auto_groups", "source_posture_checks"]

    private static func isSame(_ one: JSONValue?, _ other: JSONValue?, in field: String) -> Bool {
        if memberships.contains(field), let one = one?.array, let other = other?.array {
            return Set(one.map(member)) == Set(other.map(member))
        }
        return (one ?? .null) == (other ?? .null)
    }

    /// An edit holds IDs where the answer holds objects, and their names and counts change on their own.
    private static func member(_ entry: JSONValue) -> JSONValue {
        guard let id = entry.id else { return entry }
        // Only resources have a type.
        guard let type = entry["type"] else { return .string(id) }
        return .array([.string(id), type])
    }
}
