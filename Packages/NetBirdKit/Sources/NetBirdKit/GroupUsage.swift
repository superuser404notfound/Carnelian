/// What keeps the server from deleting a group, as far as the app looks. Routes, DNS and network resources can too.
public struct GroupUsage: Equatable, Sendable {
    /// The ID stands in for a missing name, for users the email comes before it.
    public let policyNames, setupKeyNames, userNames: [String]
    /// Entries that may use the group too. The app could not read enough of them to tell.
    public let unreadable: Int

    public init(policyNames: [String], setupKeyNames: [String], userNames: [String], unreadable: Int) {
        self.policyNames = policyNames
        self.setupKeyNames = setupKeyNames
        self.userNames = userNames
        self.unreadable = unreadable
    }

    /// Nil lists could not be read and make `isComplete` false. Single entries that could not be are in `unreadable`.
    /// Entries skipped while loading (`ModelList.skipped`) are not known here. The caller has to look at those too.
    /// Disabled policies and revoked keys count, the server refuses the deletion for them as well.
    public static func of(
        group id: String,
        policies: [Policy]?,
        setupKeys: [SetupKey]?,
        users: [User]?
    ) -> (usage: GroupUsage, isComplete: Bool) {
        var unreadable = 0
        func names<M>(_ models: [M]?, uses: (M) -> Bool?, name: (M) -> String) -> [String] {
            (models ?? []).filter { model in
                guard let answer = uses(model) else {
                    unreadable += 1
                    return false
                }
                return answer
            }.map(name)
        }

        let usage = GroupUsage(
            policyNames: names(policies, uses: { uses(id, in: $0) }, name: { firstText($0.name) ?? $0.id }),
            setupKeyNames: names(setupKeys, uses: { $0.autoGroupIDs?.contains(id) }, name: { firstText($0.name) ?? $0.id }),
            userNames: names(users, uses: { $0.autoGroupIDs?.contains(id) }, name: { firstText($0.name, $0.email) ?? $0.id }),
            unreadable: unreadable
        )
        return (usage, policies != nil && setupKeys != nil && users != nil)
    }

    /// Nil when it cannot be told.
    private static func uses(_ id: String, in policy: Policy) -> Bool? {
        guard let rules = policy.rules else { return nil }
        let sides = rules.flatMap { [$0.sourceGroupIDs, $0.destinationGroupIDs] }
        // One readable list with the group in it is enough.
        if sides.contains(where: { $0?.contains(id) == true }) { return true }
        return sides.contains { $0 == nil } ? nil : false
    }

    private static func firstText(_ texts: String?...) -> String? {
        texts.compactMap(\.self).first { !$0.isEmpty }
    }
}
