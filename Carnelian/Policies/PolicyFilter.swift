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
        guard let name = rule.protocolName, !name.isEmpty, !PolicyText.knownProtocols.contains(name) else { return .unreadable }
        return .unknownProtocol(name)
    }
}

extension Policy.Rule {
    var hidesUser: Bool { protocolName == PolicyDraft.sshProtocol && (raw["sourceResource"] ?? .null) != .null }
}
