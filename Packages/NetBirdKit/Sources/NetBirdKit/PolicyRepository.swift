/// IDs a policy names that were not found in the list of the server. Mostly they are deleted, but a group made a moment ago
/// is not in there either, nor is an entry that cannot be read. The server would drop them and say nothing: a group takes
/// its access with it, and without a posture check the policy is open to devices that fail it. A peer it does not even look
/// up, and the policy is saved with one that is gone.
public enum MissingReference: Error, Equatable, Sendable {
    case groups(Set<String>), postureChecks(Set<String>), peers(Set<String>)
}

/// Why a policy was not written. Nothing was changed.
public enum PolicyWriteError: Error, Equatable, Sendable {
    case api(APIError)
    /// The draft cannot be sent like this.
    case problems(Set<PolicyDraft.Problem>)
    /// `PolicyDraft` does not represent the policy, as it was or as it is now.
    case notRepresentable
    case missing(MissingReference)
}

public struct PolicyRepository: Sendable {
    private let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// For one confirmed change.
    public func limited(by deadline: WriteDeadline) -> PolicyRepository {
        PolicyRepository(client: client.limited(by: deadline))
    }

    public func policies() async throws(APIError) -> ModelList<Policy> {
        try ModelList(raw: await client.get("/api/policies"))
    }

    public func policy(id: String) async throws(APIError) -> Policy {
        guard let policy = Policy(raw: try await client.get(Self.path(id))), policy.id == id else { throw .unexpectedResponse }
        return policy
    }

    public func postureChecks() async throws(APIError) -> ModelList<PostureCheck> {
        try ModelList(raw: await client.get("/api/posture-checks"))
    }

    /// An error means that nothing was created.
    /// `.missing` also comes when the user may not read the groups, posture checks or peers, then nobody can tell.
    /// `.outcomeUnknown` also stands for a policy that came back different from the draft.
    public func create(_ draft: PolicyDraft) async throws(PolicyWriteError) -> CreateOutcome<Policy> {
        guard !client.isReadOnly else { throw .api(.readOnly) }
        guard draft.problems.isEmpty else { throw .problems(draft.problems) }
        let new = draft.sentAsNew
        let known = try await Self.wrapped { () throws(APIError) in try await self.known(for: new, had: PolicyDraft()) }
        try known.check(new, had: PolicyDraft())

        return try await Self.wrapped { () throws(APIError) in
            try await client.create("/api/policies", body: new.body(changing: PolicyField.allCases).object ?? [:]) { answer in
                Policy(raw: answer).flatMap { Self.shows($0, new) ? $0 : nil }
            }
        }
    }

    /// `original` is the policy the draft was made from. The changes go on top of what the server has now.
    /// `shown` are the conflicts the user saw before choosing the own values, empty at first. One that was not among them,
    /// or has another value by now, comes back as a conflict again. Everything else of the other person stays.
    ///
    /// An error means that nothing was changed.
    /// `.missing` is about the policy as it would be sent. If the user may not read the groups, posture checks or peers,
    /// only those the policy has already can be sent. A peer that it has already is never missing.
    ///
    /// A conflict has the server's name of the field and both values: `sources` and `destinations` as a list of IDs or as
    /// a resource, `ports` as texts like "80" and "1000-2000", `authorized_groups` with null for full access.
    /// Only name and description merge on their own. If both sides changed anything else, every such field of the other
    /// person that is not as in the draft is a conflict, also one the user never touched. `mine` is what would be sent.
    public func save(
        _ original: Policy,
        draft: PolicyDraft,
        overwriting shown: [FieldConflict]
    ) async throws(PolicyWriteError) -> SaveOutcome<Policy> {
        guard !client.isReadOnly else { throw .api(.readOnly) }
        guard let start = PolicyDraft(original)?.sent else { throw .notRepresentable }
        guard draft.problems.isEmpty else { throw .problems(draft.problems) }
        let mine = draft.sent(inPlaceOf: start)
        // Before the policy, which has to be as fresh as possible.
        let known = try await Self.wrapped { () throws(APIError) in
            // After a conflict the peer can be one that the policy has no longer.
            try await self.known(for: mine, had: shown.isEmpty ? start : PolicyDraft())
        }
        let (fresh, now) = try await writable(id: original.id)

        let change = PolicyChange(start: start, mine: mine, now: now)
        guard change.conflicts.allSatisfy(shown.contains) else { return .conflict(change.conflicts) }
        guard !change.after.isSame(as: now) else { return .saved(fresh) }
        try known.check(change.after, had: now)

        // The rule gets these from the policy even if only something else changed, as in the dashboard.
        let fields = PolicyField.allCases.filter {
            [.name, .description, .enabled].contains($0) || $0.value(in: change.after) != $0.value(in: now)
        }
        return try await put(change.after, changing: fields, on: fresh, had: now)
    }

    /// Switches the policy with its rule and leaves everything else as the server has it. Nothing is written when it is
    /// so already.
    /// Switching on gives a conflict when the policy differs from `original` in more than its name and description, because
    /// then it is another one than the user saw. Switching off does so only for another action or one that could not be
    /// read in `original`: without a rule that blocks, more is allowed. Load the policy again, show it, and switch that one.
    /// An error means that nothing was changed. `.missing` never comes.
    public func setEnabled(_ original: Policy, to isEnabled: Bool) async throws(PolicyWriteError) -> SaveOutcome<Policy> {
        guard !client.isReadOnly else { throw .api(.readOnly) }
        let (fresh, now) = try await writable(id: original.id)
        guard now.isEnabled != isEnabled else { return .saved(fresh) }
        if isEnabled {
            guard let seen = PolicyDraft(original)?.sent else { throw .notRepresentable }
            let others = PolicyField.changed(from: seen, to: now).intersection(PolicyField.access)
            guard others.isEmpty else { return .conflict(PolicyMerge.conflicts(in: others, mine: seen, now: now)) }
        } else {
            let seen = original.rules?.first?.action
            guard seen == now.action else {
                return .conflict([FieldConflict(field: PolicyField.action.rawValue, mine: seen.map(JSONValue.string), theirs: .string(now.action))])
            }
        }
        var draft = now
        draft.isEnabled = isEnabled
        return try await put(draft, changing: [.enabled], on: fresh, had: now)
    }

    /// After `.outcomeUnknown` and `.serverFailure` the policy may be gone all the same, so load again.
    public func delete(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(id), body: nil)
    }

    // MARK: - Helpers

    private func writable(id: String) async throws(PolicyWriteError) -> (Policy, PolicyDraft) {
        let policy = try await Self.wrapped { () throws(APIError) in try await self.policy(id: id) }
        guard let draft = PolicyDraft(policy) else { throw .notRepresentable }
        return (policy, draft.sent)
    }

    private func put(
        _ draft: PolicyDraft,
        changing fields: [PolicyField],
        on fresh: Policy,
        had now: PolicyDraft
    ) async throws(PolicyWriteError) -> SaveOutcome<Policy> {
        try await Self.wrapped { () throws(APIError) in
            try await client.put(
                Self.path(fresh.id), id: fresh.id,
                body: draft.body(changing: fields, in: RequestShape.policy.request(from: fresh.raw)),
                // All of it. A posture check that went missing right now is no change of the user, but it opens the policy.
                shows: { Self.shows($0, draft) },
                isUntouched: { Self.shows($0, now) }
            ) { () throws(APIError) in try await policy(id: fresh.id) }
        }
    }

    private static func shows(_ policy: Policy, _ draft: PolicyDraft) -> Bool {
        PolicyDraft(policy)?.sent.isSame(as: draft) == true
    }

    /// What the server lists. Nil when it was not asked, or when the user may not see it.
    private struct Known {
        var groupIDs, postureCheckIDs, peerIDs: Set<String>?

        /// `had` is what the server showed right now. Without a list only that may be sent.
        func check(_ draft: PolicyDraft, had now: PolicyDraft) throws(PolicyWriteError) {
            let groups = draft.groupIDs.subtracting(groupIDs ?? now.groupIDs)
            guard groups.isEmpty else { throw .missing(.groups(groups)) }
            let checks = draft.postureCheckIDs.subtracting(postureCheckIDs ?? now.postureCheckIDs)
            guard checks.isEmpty else { throw .missing(.postureChecks(checks)) }
            let peers = draft.peerIDs.subtracting(now.peerIDs).subtracting(peerIDs ?? [])
            guard peers.isEmpty else { throw .missing(.peers(peers)) }
        }
    }

    private func known(for draft: PolicyDraft, had old: PolicyDraft) async throws(APIError) -> Known {
        var known = Known()
        if !draft.groupIDs.isEmpty { known.groupIDs = try await ids("/api/groups", NetBirdGroup.self) }
        if !draft.postureCheckIDs.isEmpty { known.postureCheckIDs = try await ids("/api/posture-checks", PostureCheck.self) }
        if !draft.peerIDs.isSubset(of: old.peerIDs) { known.peerIDs = try await ids("/api/peers", Peer.self) }
        return known
    }

    /// Entries that cannot be read count as missing.
    private func ids<M: RawModel>(_ path: String, _: M.Type) async throws(APIError) -> Set<String>? {
        do {
            return Set(try ModelList<M>(raw: await client.get(path)).items.map(\.id))
        } catch {
            guard error == .forbidden else { throw error }
            return nil
        }
    }

    private static func wrapped<T>(_ body: () async throws(APIError) -> T) async throws(PolicyWriteError) -> T {
        do {
            return try await body()
        } catch {
            throw .api(error)
        }
    }

    private static func path(_ id: String) -> String {
        "/api/policies/" + APIClient.pathComponent(id)
    }
}
