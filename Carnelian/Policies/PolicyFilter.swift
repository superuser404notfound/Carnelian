import Foundation
import NetBirdKit

struct PolicyFilter: Equatable {
    nonisolated enum Status: CaseIterable {
        case on, off
    }

    var status: Status?
    var text = ""
}

/// What the list of policies shows for a filter.
struct PolicyListModel {
    let list: ModelList<Policy>
    var filter = PolicyFilter()
    let names: PolicyNames

    /// Two policies can have the same name, so the ID decides then.
    var visible: [Policy] {
        list.items.filter(matches).sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
    }

    /// Every word has to be somewhere in the name of the policy or of one of its groups.
    private func matches(_ policy: Policy) -> Bool {
        if let status = filter.status, policy.isOn != (status == .on) { return false }
        let words = filter.text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let places = [policy.displayName] + PolicyNames.End.allCases.flatMap { names.side(policy.rules ?? [], $0).members }.filter { $0.kind == .group }.map(\.name)
        return words.allSatisfy { word in places.contains { $0.localizedStandardContains(word) } }
    }

    /// A policy in an unknown state is only in "All".
    func count(_ status: PolicyFilter.Status?) -> Int { status.map { status in list.items.count { $0.isOn == (status == .on) } } ?? list.items.count }
}

/// Why the app must not write a policy, see `PolicyDraft.init(_:)`.
enum PolicyLimit: Equatable {
    case severalRules
    /// SSH access with one peer as the source. It can be temporary and for one user, and the server does not show that.
    case hiddenUser
    case unknownProtocol(String)
    /// SSH users of a group that is no source. A change would drop them. Unless the policy is off or blocks, the server may let
    /// them in.
    case strangeSSHUsers(mayLetIn: Bool)
    /// One side has nobody on it.
    case emptySide
    case unreadable
}

extension Policy {
    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? id }

    /// Whether it does anything. If the policy or its rule is off, it does not. Nil if the server does not say it.
    var isOn: Bool? {
        if let draft = PolicyDraft(self) { return draft.isEnabled }
        if isEnabled == false { return false }
        guard let rules, !rules.isEmpty else { return nil }
        if rules.allSatisfy({ $0.isEnabled == false }) { return false }
        return isEnabled == true && rules.contains { $0.isEnabled == true } ? true : nil
    }
}

@MainActor extension Policy {
    /// Nil if it can be written.
    var limit: PolicyLimit? {
        guard PolicyDraft(self) == nil else { return nil }
        guard let rules, let rule = rules.first else { return .unreadable }
        if rules.count > 1 { return .severalRules }
        if rule.hidesUser { return .hiddenUser }
        // `PolicyDraft` knows these.
        if let name = rule.protocolName, !name.isEmpty, !PolicyText.knownProtocols.contains(name) { return .unknownProtocol(name) }
        let strangers = !rule.strangeSSHGroups.isEmpty, empty = PolicyNames.End.allCases.filter(rule.isEmpty)
        // It can be written once these are out of the way, so everything in it was readable.
        guard strangers || !empty.isEmpty, let mended = without(strangers, empty), PolicyDraft(mended) != nil else { return .unreadable }
        return strangers ? .strangeSSHUsers(mayLetIn: PolicyText.letsIn(rule, isPolicyOn: isOn)) : .emptySide
    }

    private func without(_ users: Bool, _ sides: [PolicyNames.End]) -> Policy? {
        guard case .object(var policy) = raw, case .array(let rules)? = policy["rules"], case .object(var rule)? = rules.first else { return nil }
        if users { rule["authorized_groups"] = nil }
        for side in sides { rule[side.groups] = .array([.object(["id": .string("somebody")])]) }
        policy["rules"] = .array([.object(rule)])
        return Policy(raw: .object(policy))
    }
}

extension Policy.Rule {
    /// Groups with SSH users that are not a source.
    var strangeSSHGroups: Set<String> {
        guard protocolName == PolicyDraft.sshProtocol, let users = authorizedGroups, let sources = sourceGroupIDs else { return [] }
        return Set(users.keys).subtracting(sources)
    }

    /// The server says that nobody is on this side, with null or an empty list. A missing side is unknown.
    @MainActor func isEmpty(_ end: PolicyNames.End) -> Bool {
        raw[end.groups] != nil && (end == .source ? sourceGroupIDs : destinationGroupIDs)?.isEmpty == true && (raw[end.resource] ?? .null) == .null
    }

    var hidesUser: Bool { protocolName == PolicyDraft.sshProtocol && (raw["sourceResource"] ?? .null) != .null }
}
