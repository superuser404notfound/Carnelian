public enum SaveOutcome<M: Sendable>: Sendable {
    case saved(M)
    /// Nothing was sent. Ask the user, then save again with `overwrite` or drop the edit.
    case conflict([FieldConflict])
    /// `current` is what the server had right after, nil when it could not be asked.
    case outcomeUnknown(current: M?)
    /// The server got the change and refused it. It may have taken a part all the same.
    case refused(APIError)
}

/// Group IDs. A group that already was as wanted is in neither list.
public struct GroupChangeResult: Equatable, Sendable {
    public let changed: [String]
    /// Refused or not tried, so nothing was changed.
    public let failed: [String]
    /// Sent, but neither the answer nor a look afterwards came back. The server may have done it or not.
    public let unknown: [String]

    /// Why the rest was not tried: the login, the connection, the certificate or the deadline. Nil when it ran through,
    /// also when a failed join kept the peer in its old groups.
    public let stoppedBy: APIError?

    public init(changed: [String], failed: [String], unknown: [String] = [], stoppedBy: APIError? = nil) {
        self.changed = changed
        self.failed = failed
        self.unknown = unknown
        self.stoppedBy = stoppedBy
    }
}

public struct PeerRepository: Sendable {
    private let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// For one confirmed change.
    public func limited(by deadline: WriteDeadline) -> PeerRepository {
        PeerRepository(client: client.limited(by: deadline))
    }

    public func peers() async throws(APIError) -> ModelList<Peer> {
        try ModelList(raw: await client.get("/api/peers"))
    }

    public func peer(id: String) async throws(APIError) -> Peer {
        guard let peer = Peer(raw: try await client.get(Self.path(id))), peer.id == id else { throw .unexpectedResponse }
        return peer
    }

    /// These carry fewer fields than the peers from `peers()`.
    public func accessiblePeers(id: String) async throws(APIError) -> ModelList<Peer> {
        try ModelList(raw: await client.get(Self.path(id) + "/accessible-peers"))
    }

    /// The full list. Which groups a peer is in, only their member lists can say for certain.
    public func groups() async throws(APIError) -> ModelList<NetBirdGroup> {
        try ModelList(raw: await client.get("/api/groups"))
    }

    public func policies() async throws(APIError) -> ModelList<Policy> {
        try ModelList(raw: await client.get("/api/policies"))
    }

    /// A peer only has the ID of its user. Per ID, users without a name have their email here.
    public func userNames() async throws(APIError) -> [String: String] {
        guard case .array(let users) = try await client.get("/api/users") else { throw .unexpectedResponse }
        var names: [String: String] = [:]
        for user in users {
            guard let id = user.id else { continue }
            names[id] = ["name", "email"].compactMap { user[$0]?.string }.first { !$0.isEmpty }
        }
        return names
    }

    public func delete(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(id), body: nil)
    }

    /// `original` is the peer the user started from. The edits go on top of what the server has now.
    /// `overwrite` skips the question about fields that somebody else changed too, everything else of theirs stays.
    /// An error means that nothing was changed.
    /// Throws `.unexpectedResponse` without writing when an edit is not for a writable field or the peer is incomplete.
    public func save(
        _ original: Peer,
        edits: [String: JSONValue],
        overwrite: Bool
    ) async throws(APIError) -> SaveOutcome<Peer> {
        guard !client.isReadOnly else { throw .readOnly }
        guard RequestShape.peer.accepts(edits) else { throw .unexpectedResponse }

        let fresh = try await peer(id: original.id)
        guard RequestShape.peer.isComplete(fresh.raw) else { throw .unexpectedResponse }

        let changes = ObjectMerge.changes(in: edits, from: original.raw)
        let merged: JSONValue
        switch ObjectMerge.apply(edits: changes, original: overwrite ? fresh.raw : original.raw, current: fresh.raw) {
        case .conflict(let conflicts): return .conflict(conflicts)
        case .ready(let value): merged = value
        }
        guard merged != fresh.raw else { return .saved(fresh) }

        guard var body = RequestShape.peer.request(from: merged).object else { throw .unexpectedResponse }
        // The server keeps an address that is left out. Sending an unedited one could undo a change made just now.
        for field in ["ip", "ipv6"] where changes[field] == nil { body[field] = nil }

        do {
            let answer = try await client.write(.put, Self.path(original.id), body: .object(body))
            if let saved = Peer(raw: answer), saved.id == original.id { return .saved(saved) }
        } catch {
            switch error {
            case .outcomeUnknown: break
            case .rejected, .serverFailure: return .refused(error)
            // Every answer the server or a proxy can give. NetBird 0.86.0 saves an address before it looks at the rest.
            case .unauthorized, .forbidden, .notFound, .unsupportedByServer, .redirectRefused, .unexpectedResponse:
                guard body["ip"] != nil || body["ipv6"] != nil else { throw error }
                return .refused(error)
            case .unreachable, .certificateRejected, .certificateChanged, .clientCertificateRequired, .readOnly, .deadlinePassed:
                throw error
            }
        }
        return .outcomeUnknown(current: try? await peer(id: original.id))
    }

    /// Changes only the groups that differ between `from` and `to`, one after another. The server has no request
    /// for all of them at once, so some can fail while others are changed.
    /// The group All cannot be changed and counts as failed when it would have to be.
    /// The peer leaves a group only after every join worked, or it could end up in neither.
    public func setGroups(
        peerID: String,
        from: Set<String>,
        to: Set<String>
    ) async throws(APIError) -> GroupChangeResult {
        guard !client.isReadOnly else { throw .readOnly }
        guard !peerID.isEmpty else { throw .unexpectedResponse }

        // Joining first: leaving may cut the connection to the server that the rest still needs.
        let steps = to.subtracting(from).sorted().map { (id: $0, joins: true) }
            + from.subtracting(to).sorted().map { (id: $0, joins: false) }
        var changed: [String] = []
        var failed: [String] = []
        var unknown: [String] = []
        var allJoined = true
        for (index, step) in steps.enumerated() {
            if !step.joins, !allJoined {
                failed.append(step.id)
                continue
            }
            do {
                switch try await setMembership(of: peerID, in: step.id, to: step.joins) {
                case .changed: changed.append(step.id)
                case .alreadyDone: break
                case .failed:
                    failed.append(step.id)
                    if step.joins { allJoined = false }
                case .unknown(let error):
                    unknown.append(step.id)
                    if step.joins { allJoined = false }
                    if let error, Self.stops(error) {
                        let rest = steps[(index + 1)...].map(\.id)
                        return GroupChangeResult(changed: changed, failed: failed + rest, unknown: unknown, stoppedBy: error)
                    }
                }
            } catch {
                if Self.stops(error) {
                    let rest = steps[index...].map(\.id)
                    return GroupChangeResult(changed: changed, failed: failed + rest, unknown: unknown, stoppedBy: error)
                }
                failed.append(step.id)
                if step.joins { allJoined = false }
            }
        }
        return GroupChangeResult(changed: changed, failed: failed, unknown: unknown)
    }

    /// The next group would fail the same way.
    private static func stops(_ error: APIError) -> Bool {
        switch error {
        case .unauthorized, .unreachable, .certificateChanged, .certificateRejected, .clientCertificateRequired, .deadlinePassed: true
        default: false
        }
    }

    private enum Step {
        case changed, alreadyDone, failed
        /// Sent. Why the look afterwards failed, nil if it brought something unreadable.
        case unknown(APIError?)
    }

    private func setMembership(of peerID: String, in groupID: String, to joins: Bool) async throws(APIError) -> Step {
        let path = "/api/groups/" + APIClient.pathComponent(groupID)
        // Loaded right before the PUT, which replaces the whole member list.
        let group = try await client.get(path)
        guard group.id == groupID, RequestShape.group.isComplete(group),
              let members = RequestShape.peerIDs(ofGroup: group)
        else { return .failed }
        if members.contains(peerID) == joins { return .alreadyDone }
        guard group["name"]?.string != "All", var body = RequestShape.group.request(from: group).object
        else { return .failed }

        let wanted = joins ? members + [peerID] : members.filter { $0 != peerID }
        body["peers"] = .array(wanted.map(JSONValue.string))

        var answer: JSONValue?
        do {
            answer = try await client.write(.put, path, body: .object(body))
        } catch {
            guard error == .outcomeUnknown else { throw error }
        }
        if answer?.id != groupID || answer.flatMap(RequestShape.peerIDs) == nil {
            do {
                answer = try await client.get(path)
            } catch {
                return .unknown(error)
            }
        }
        guard let answer, answer.id == groupID, let after = RequestShape.peerIDs(ofGroup: answer) else { return .unknown(nil) }
        return after.contains(peerID) == joins ? .changed : .failed
    }

    private static func path(_ id: String) -> String {
        "/api/peers/" + APIClient.pathComponent(id)
    }
}
