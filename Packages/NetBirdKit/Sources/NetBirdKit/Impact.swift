/// What is directly attached to a peer. It does not say who really loses access.
public struct PeerImpact: Equatable, Sendable {
    public let groupNames: [String]
    public let policyNames: [String]
    /// Policies that may be attached too. The app could not read enough of them to tell.
    public let unreadablePolicies: Int
    /// Groups that show no readable member list or fewer members than they count.
    public let unreadableGroups: Int

    public init(groupNames: [String], policyNames: [String], unreadablePolicies: Int, unreadableGroups: Int) {
        self.groupNames = groupNames
        self.policyNames = policyNames
        self.unreadablePolicies = unreadablePolicies
        self.unreadableGroups = unreadableGroups
    }
}

/// `groups` has to be the full list. A policy on a group that is missing there counts as unreadable.
public func impact(ofRemoving peer: Peer, groups: [NetBirdGroup], policies: [Policy]) -> PeerImpact {
    var memberships: [String: Bool] = [:]
    var unreadableGroups = 0
    for group in groups {
        let isWhole = RequestShape.peerIDs(ofGroup: group.raw) != nil
        if !isWhole { unreadableGroups += 1 }
        // A shortened list still proves who is in it, but not who is missing.
        let isMember = group.peerIDs?.contains(peer.id) == true
        memberships[group.id] = isMember ? true : isWhole ? false : nil
    }

    var policyNames: [String] = []
    var unreadablePolicies = 0
    for policy in policies {
        switch isAttached(policy, to: peer.id, memberships: memberships) {
        case true?: policyNames.append(policy.name ?? policy.id)
        case false?: break
        case nil: unreadablePolicies += 1
        }
    }
    return PeerImpact(
        groupNames: groups.filter { memberships[$0.id] == true }.map { $0.name ?? $0.id },
        policyNames: policyNames,
        unreadablePolicies: unreadablePolicies,
        unreadableGroups: unreadableGroups
    )
}

// In both functions nil means it cannot be told.

private func isAttached(_ policy: Policy, to peerID: String, memberships: [String: Bool]) -> Bool? {
    if policy.isEnabled == false { return false }
    guard let rules = policy.rules else { return nil }
    let attached = any(rules.map { rule in
        if rule.isEnabled == false { return false }
        let named = names(rule, peerID, memberships)
        return named == true && rule.isEnabled == nil ? nil : named
    })
    return attached == true && policy.isEnabled == nil ? nil : attached
}

private func names(_ rule: Policy.Rule, _ peerID: String, _ memberships: [String: Bool]) -> Bool? {
    let groups = [rule.sourceGroupIDs, rule.destinationGroupIDs].map { ids in
        ids.flatMap { any($0.map { memberships[$0] }) }
    }
    let resources = [("sourceResource", rule.sourceResource), ("destinationResource", rule.destinationResource)]
        .map { field, resource -> Bool? in
            if let resource { return resource.id == peerID }
            return (rule.raw[field] ?? .null) == .null ? false : nil
        }
    return any(groups + resources)
}

/// One yes is enough. Without one, a single unknown leaves it open.
private func any(_ answers: [Bool?]) -> Bool? {
    if answers.contains(true) { return true }
    return answers.contains(nil) ? nil : false
}
