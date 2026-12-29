/// What the user changed. Members are said as a difference, so those somebody else added or removed meanwhile stay so.
public struct GroupChange: Equatable, Sendable {
    /// Nil leaves the name alone.
    public var name: String?
    public var adding, removing: Set<String>

    public init(name: String? = nil, adding: Set<String> = [], removing: Set<String> = []) {
        self.name = name
        self.adding = adding
        self.removing = removing
    }
}

public struct GroupRepository: Sendable {
    private let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// For one confirmed change.
    public func limited(by deadline: WriteDeadline) -> GroupRepository {
        GroupRepository(client: client.limited(by: deadline))
    }

    public func groups() async throws(APIError) -> ModelList<NetBirdGroup> {
        try ModelList(raw: await client.get("/api/groups"))
    }

    public func group(id: String) async throws(APIError) -> NetBirdGroup {
        guard let group = NetBirdGroup(raw: try await client.get(Self.path(id))), group.id == id
        else { throw .unexpectedResponse }
        return group
    }

    /// An error means that nothing was created. The name All throws `.unexpectedResponse`.
    public func create(name: String, peerIDs: [String]) async throws(APIError) -> CreateOutcome<NetBirdGroup> {
        guard !client.isReadOnly else { throw .readOnly }
        guard name != NetBirdGroup.nameOfAll else { throw .unexpectedResponse }
        let body = RequestShape.group.request(from: .object([
            "name": .string(name),
            "peers": .array(peerIDs.map(JSONValue.string)),
        ]))
        do {
            let answer = try await client.write(.post, "/api/groups", body: body)
            return NetBirdGroup(raw: answer).map(CreateOutcome.created) ?? .outcomeUnknown
        } catch {
            switch error {
            // The server can fail after it made the group.
            case .outcomeUnknown, .serverFailure: return .outcomeUnknown
            default: throw error
            }
        }
    }

    /// `original` is the group the user started from. The change goes on top of what the server has now.
    /// `overwrite` skips the question about a name that somebody else changed too.
    /// An error means that nothing was changed.
    /// Throws `.unexpectedResponse` without writing for the group All, the name All, a peer both added and removed,
    /// and when the group may have members or resources that the server does not show.
    public func save(
        _ original: NetBirdGroup,
        change: GroupChange,
        overwrite: Bool
    ) async throws(APIError) -> SaveOutcome<NetBirdGroup> {
        guard !client.isReadOnly else { throw .readOnly }
        guard !original.isAll, change.name != NetBirdGroup.nameOfAll, change.adding.isDisjoint(with: change.removing)
        else { throw .unexpectedResponse }

        let fresh = try await group(id: original.id)
        guard !fresh.isAll else { throw .unexpectedResponse }

        let edits = ObjectMerge.changes(in: change.name.map { ["name": .string($0)] } ?? [:], from: original.raw)
        if !overwrite, case .conflict(let conflicts) = ObjectMerge.apply(edits: edits, original: original.raw, current: fresh.raw) {
            return .conflict(conflicts)
        }
        var change = change
        // A name that was not edited must not undo a new one from somebody else.
        change.name = edits["name"]?.string

        let body: JSONValue
        switch GroupStep(change, on: fresh.raw) {
        case .alreadyDone: return .saved(fresh)
        case .impossible: throw .unexpectedResponse
        case .put(let value): body = value
        }

        do {
            let answer = try await client.write(.put, Self.path(original.id), body: body)
            if let saved = NetBirdGroup(raw: answer), saved.id == original.id, case .alreadyDone = GroupStep(change, on: answer) {
                return .saved(saved)
            }
        } catch {
            switch error {
            case .outcomeUnknown: break
            case .rejected, .serverFailure: return .refused(error)
            default: throw error
            }
        }
        return .outcomeUnknown(current: try? await group(id: original.id))
    }

    /// The server refuses while something uses the group, `.rejected` has its reason.
    /// After `.outcomeUnknown` and `.serverFailure` the group may be gone all the same, so load again.
    public func delete(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(id), body: nil)
    }

    static func path(_ id: String) -> String {
        "/api/groups/" + APIClient.pathComponent(id)
    }
}

/// What a change needs on a group loaded right before. The only place that makes the body of a group PUT,
/// which replaces the whole member list.
enum GroupStep {
    case alreadyDone
    case put(JSONValue)
    /// The group All, or one that may have more than it shows.
    case impossible

    init(_ change: GroupChange, on group: JSONValue) {
        guard RequestShape.group.isComplete(group), let members = RequestShape.peerIDs(ofGroup: group) else {
            self = .impossible
            return
        }
        let name = group["name"]?.string
        let wanted = members.filter { !change.removing.contains($0) } + change.adding.subtracting(members).sorted()
        if wanted == members, change.name == nil || change.name == name {
            self = .alreadyDone
            return
        }
        guard name != NetBirdGroup.nameOfAll, var body = RequestShape.group.request(from: group).object else {
            self = .impossible
            return
        }
        body["peers"] = .array(wanted.map(JSONValue.string))
        if let name = change.name { body["name"] = .string(name) }
        self = .put(.object(body))
    }
}
