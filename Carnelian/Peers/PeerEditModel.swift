import Foundation
import NetBirdKit
import Observation

/// One showing of the form for a peer. It ends with a report once something may have changed on the server.
@Observable final class PeerEditModel: Identifiable {
    enum Field: String, CaseIterable {
        case name, ip, ipv6
        case ssh = "ssh_enabled"
        case loginExpiration = "login_expiration_enabled"
        case inactivityExpiration = "inactivity_expiration_enabled"
    }

    enum Side {
        case mine, theirs
    }

    enum Problem: Equatable {
        /// Nothing was changed.
        case error(APIError)
        /// The server's data did not fit the form, and it does not say which part.
        case nothingSaved
        /// The server refused the rest, but has these new addresses.
        case onlyAddressSaved([String], APIError)
        /// The server refused something, and nobody knows whether it took the new address before that.
        case addressUnknown(APIError)
    }

    var name: String
    var ip: String
    var ipv6: String
    var isSSHEnabled: Bool
    var isLoginExpirationEnabled: Bool
    var isInactivityExpirationEnabled: Bool
    var groupIDs: Set<String>

    /// Somebody else changed these fields too, and nothing was saved. The user picks a side for each.
    private(set) var conflicts: [FieldConflict] = []
    var choices: [String: Side] = [:]
    private(set) var problem: Problem?
    private(set) var isSaving = false
    /// Not nil once the form has nothing left to do.
    private(set) var report: PeerSaveReport?

    /// Fields the server did not send are not offered.
    @ObservationIgnored let fields: Set<Field>
    /// Nil if it is not certain which groups the peer is in. Then they cannot be changed.
    @ObservationIgnored let groupsBefore: Set<String>?
    /// Why the groups are missing.
    @ObservationIgnored let groupsProblem: APIError?
    /// For the choice, by name.
    @ObservationIgnored let groups: [NetBirdGroup]

    /// What the changes are compared with.
    private(set) var original: Peer
    @ObservationIgnored private let repository: PeerRepository
    @ObservationIgnored private let surroundings: PeerSurroundings
    @ObservationIgnored private let ownAddresses: Set<String>
    @ObservationIgnored private let reload: () async -> Peer?

    /// `reload` gives the peer as the server has it now, or nil if it did not answer or the session is over.
    init(
        peer: Peer,
        groups: ModelList<NetBirdGroup>?,
        repository: PeerRepository,
        policies: ModelList<Policy>? = nil,
        groupsProblem: APIError? = nil,
        ownAddresses: Set<String> = [],
        reload: @escaping () async -> Peer? = { nil }
    ) {
        original = peer
        self.repository = repository
        self.ownAddresses = ownAddresses
        self.reload = reload
        self.groupsProblem = groupsProblem
        surroundings = PeerSurroundings(groups: groups, policies: policies)
        self.groups = (groups?.items ?? []).sorted {
            PeerListModel.isOrdered($0.displayName, $1.displayName) ?? ($0.id < $1.id)
        }
        let before = groups.flatMap { Self.memberships(of: peer.id, in: $0) }
        groupsBefore = before
        groupIDs = before ?? []
        fields = peer.isEditable ? Set(Field.allCases.filter { Self.value(of: $0, in: peer) != nil }) : []
        name = peer.name ?? ""
        ip = peer.ip ?? ""
        ipv6 = peer.ipv6 ?? ""
        isSSHEnabled = peer.isSSHEnabled ?? false
        isLoginExpirationEnabled = peer.isLoginExpirationEnabled ?? false
        isInactivityExpirationEnabled = peer.isInactivityExpirationEnabled ?? false
    }

    /// Nil as soon as one group may have members that the answer does not show.
    static func memberships(of peerID: Peer.ID, in groups: ModelList<NetBirdGroup>) -> Set<String>? {
        guard groups.skipped == 0 else { return nil }
        var found: Set<String> = []
        for group in groups.items {
            guard let members = group.allPeerIDs else { return nil }
            if members.contains(peerID) { found.insert(group.id) }
        }
        return found
    }

    // MARK: Changes

    private static func value(of field: Field, in peer: Peer) -> JSONValue? {
        switch field {
        case .name: peer.name.map(JSONValue.string)
        case .ip: peer.ip.map(JSONValue.string)
        case .ipv6: peer.ipv6.map(JSONValue.string)
        case .ssh: peer.isSSHEnabled.map(JSONValue.bool)
        case .loginExpiration: peer.isLoginExpirationEnabled.map(JSONValue.bool)
        case .inactivityExpiration: peer.isInactivityExpirationEnabled.map(JSONValue.bool)
        }
    }

    /// Nil if it is as the server had it. An empty text and a missing one are the same.
    private func edit(_ field: Field) -> JSONValue? {
        func change(_ text: String, _ old: String?) -> JSONValue? {
            let (old, new) = (old ?? "", Self.trimmed(text))
            return text == old || new == old ? nil : .string(new)
        }
        func change(_ isOn: Bool, _ old: Bool?) -> JSONValue? { isOn == old ? nil : .bool(isOn) }
        return switch field {
        case .name: change(name, original.name)
        case .ip: change(ip, original.ip)
        case .ipv6: change(ipv6, original.ipv6)
        case .ssh: change(isSSHEnabled, original.isSSHEnabled)
        case .loginExpiration: change(isLoginExpirationEnabled, original.isLoginExpirationEnabled)
        case .inactivityExpiration: change(isInactivityExpirationEnabled, original.isInactivityExpirationEnabled)
        }
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Only what the user changed.
    var edits: [String: JSONValue] {
        var edits: [String: JSONValue] = [:]
        for field in fields { edits[field.rawValue] = edit(field) }
        return edits
    }

    private var changesGroups: Bool { groupsBefore.map { $0 != groupIDs } ?? false }
    var hasChanges: Bool { !edits.isEmpty || changesGroups }

    /// What the user typed and the server could only refuse.
    var invalid: Set<Field> {
        var invalid: Set<Field> = []
        let edits = edits
        if edits[Field.name.rawValue] == .string("") { invalid.insert(.name) }
        if edits[Field.ip.rawValue] != nil, !DeviceAddresses.isIPv4(Self.trimmed(ip)) { invalid.insert(.ip) }
        if edits[Field.ipv6.rawValue] != nil, !DeviceAddresses.isIPv6(Self.trimmed(ipv6)) { invalid.insert(.ipv6) }
        return invalid
    }

    var canSave: Bool {
        guard !isSaving else { return false }
        return conflicts.isEmpty ? hasChanges && invalid.isEmpty : conflicts.allSatisfy { choices[$0.field] != nil }
    }

    /// The server refuses to change the group All.
    func setMembership(in group: NetBirdGroup, _ isMember: Bool) {
        guard groupsBefore != nil, !group.isAll else { return }
        if isMember { groupIDs.insert(group.id) } else { groupIDs.remove(group.id) }
    }

    // MARK: Asking

    /// The question before `save()`, or nil if nothing in the changes can take access away. Always a new one.
    func warning() -> ChangeWarning? {
        let edits = edits
        var risks = PeerQuestions.Risks()
        if edits[Field.ip.rawValue] != nil { risks.addresses.append((original.ip ?? "", Self.trimmed(ip))) }
        if edits[Field.ipv6.rawValue] != nil { risks.addresses.append((original.ipv6 ?? "", Self.trimmed(ipv6))) }
        risks.switchesOffSSH = edits[Field.ssh.rawValue] == .bool(false)
        if let groupsBefore { risks.leaves = groupsBefore.subtracting(groupIDs) }
        guard !risks.isEmpty else { return nil }
        return PeerQuestions.save(original, risks: risks, surroundings: surroundings, ownAddresses: ownAddresses) { [self] in await save() }
    }

    /// Takes over the chosen sides. Afterwards the changes are compared with what the other person saved, so a
    /// third change in the meantime is a conflict again and not overwritten.
    func resolve() {
        guard canSave, !conflicts.isEmpty, case .object(var raw) = original.raw else { return }
        for conflict in conflicts {
            raw[conflict.field] = conflict.theirs
            if choices[conflict.field] == .theirs, let field = Field(rawValue: conflict.field) { enter(conflict.theirs, in: field) }
        }
        if let peer = Peer(raw: .object(raw)) { original = peer }
        conflicts = []
        choices = [:]
    }

    private func enter(_ value: JSONValue?, in field: Field) {
        let (text, isOn): (String, Bool) = switch value {
        case .string(let text)?: (text, false)
        case .bool(let isOn)?: ("", isOn)
        default: ("", false)
        }
        switch field {
        case .name: name = text
        case .ip: ip = text
        case .ipv6: ipv6 = text
        case .ssh: isSSHEnabled = isOn
        case .loginExpiration: isLoginExpirationEnabled = isOn
        case .inactivityExpiration: isInactivityExpirationEnabled = isOn
        }
    }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile. Only the reload is a read and may bring nothing.
    func save() async {
        guard !isSaving, report == nil, invalid.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        problem = nil

        let edits = edits
        var isUnknown = false
        if !edits.isEmpty {
            do throws(APIError) {
                switch try await repository.save(original, edits: edits, overwrite: false) {
                case .saved(let peer): original = peer
                case .conflict(let found):
                    conflicts = found
                    if found.isEmpty { problem = .nothingSaved }
                    return
                case .outcomeUnknown: isUnknown = true
                }
            } catch {
                problem = await refusal(error, edits)
                return
            }
        }

        var groupResult: GroupChangeResult?
        if let groupsBefore, changesGroups {
            let all = Array(groupsBefore.symmetricDifference(groupIDs))
            if isUnknown {
                // The connection is gone, and what follows should build on a known state.
                groupResult = GroupChangeResult(changed: [], failed: all)
            } else {
                do throws(APIError) {
                    groupResult = try await repository.setGroups(peerID: original.id, from: groupsBefore, to: groupIDs)
                } catch {
                    // Thrown before the first group.
                    guard !edits.isEmpty else {
                        problem = .error(error)
                        return
                    }
                    groupResult = GroupChangeResult(changed: [], failed: all, stoppedBy: error)
                }
            }
        }
        report = makeReport(isUnknown: isUnknown, groupResult: groupResult, reloaded: await reload())
    }

    /// NetBird 0.86.0 saves a new address first. If it then refuses another field, the address stays changed.
    private func refusal(_ error: APIError, _ edits: [String: JSONValue]) async -> Problem {
        let addresses = [Field.ip, .ipv6].filter { edits[$0.rawValue] != nil }
        switch error {
        case .rejected, .serverFailure: break
        // Nothing was sent, or the server did not look at it.
        default: return .error(error)
        }
        guard !addresses.isEmpty else { return .error(error) }
        guard let now = await reload() else { return .addressUnknown(error) }
        // By value, because the server writes an address its own way.
        func normalized(_ value: JSONValue?) -> String? {
            guard case .string(let text)? = value else { return nil }
            return DeviceAddresses.normalized(text)
        }
        let saved = addresses.filter { normalized(Self.value(of: $0, in: now)) == normalized(edits[$0.rawValue]) }
        guard !saved.isEmpty, case .object(var raw) = original.raw else { return .error(error) }
        // Only these. Anything else that is new on the server is still a conflict.
        for field in saved { raw[field.rawValue] = edits[field.rawValue] }
        if let peer = Peer(raw: .object(raw)) { original = peer }
        return .onlyAddressSaved(saved.compactMap { $0 == .ip ? now.ip : now.ipv6 }, error)
    }

    private func makeReport(isUnknown: Bool, groupResult: GroupChangeResult?, reloaded: Peer?) -> PeerSaveReport {
        var report = PeerSaveReport(isReloaded: reloaded != nil, isUnknown: isUnknown)
        guard let groupResult, let groupsBefore else { return report }
        let tried = groupResult.failed + groupResult.unknown
        // What the server has now decides.
        let now = reloaded?.groups.map { Set($0.map(\.id)) }
        let failed = now.map { now in tried.filter { now.contains($0) != groupIDs.contains($0) } } ?? groupResult.failed
        report.notJoined = names(failed.filter(groupIDs.contains))
        report.stillIn = names(failed.filter(groupsBefore.subtracting(groupIDs).contains))
        if now == nil { report.unknownGroups = names(groupResult.unknown) }
        report.isHeldBack = !isUnknown && groupResult.stoppedBy == nil && tried.contains(where: groupIDs.contains)
        report.stoppedBy = report.hasGroups ? groupResult.stoppedBy : nil
        return report
    }

    private func names(_ ids: [String]) -> [String] {
        groups.filter { ids.contains($0.id) }.map(\.displayName)
    }
}

/// What is left to say after changes were sent.
struct PeerSaveReport: Equatable {
    /// Whether the page shows what the server had afterwards.
    var isReloaded: Bool
    var isUnknown = false
    var notJoined: [String] = []
    var stillIn: [String] = []
    /// The change was sent, and nobody knows what came of it.
    var unknownGroups: [String] = []
    /// The peer stays in `stillIn` because it did not get into all of the new groups.
    var isHeldBack = false
    var stoppedBy: APIError?

    fileprivate var hasGroups: Bool { !notJoined.isEmpty || !stillIn.isEmpty || !unknownGroups.isEmpty }
    /// Everything worked as wanted.
    var isEmpty: Bool { !isUnknown && !hasGroups }

    var title: LocalizedStringResource {
        isUnknown || notJoined.isEmpty && stillIn.isEmpty ? ErrorText(.outcomeUnknown).title : LocalizedStringResource("Not all groups were changed", comment: "Title of a notice after changing the groups of a peer.")
    }

    var sentences: [LocalizedStringResource] {
        var sentences: [LocalizedStringResource] = []
        if isUnknown, isReloaded { sentences.append(ErrorText(.outcomeUnknown).advice) }
        if isUnknown, !isReloaded { sentences.append(LocalizedStringResource("The connection dropped before the server answered, so the change may have worked or not.", comment: "Notice after a change to a peer without an answer.")) }
        if !unknownGroups.isEmpty { sentences.append(LocalizedStringResource("The connection dropped before the server answered. The change to these groups may have worked or not: \(PeerQuestions.names(unknownGroups)).", comment: "Notice after changing the groups of a peer. The placeholder is one or more names of groups.")) }
        if !notJoined.isEmpty { sentences.append(LocalizedStringResource("This peer did not join: \(PeerQuestions.names(notJoined)).", comment: "Notice after changing the groups of a peer. The placeholder is one or more names of groups.")) }
        if !stillIn.isEmpty {
            sentences.append(
                isHeldBack
                    ? LocalizedStringResource("It stays in: \(PeerQuestions.names(stillIn)). It leaves groups only after it has joined all the new ones.", comment: "Notice after changing the groups of a peer. The placeholder is one or more names of groups.")
                    : LocalizedStringResource("This peer is still in: \(PeerQuestions.names(stillIn)).", comment: "Notice after changing the groups of a peer. The placeholder is one or more names of groups.")
            )
        }
        if let stoppedBy { sentences.append(ErrorText(stoppedBy).advice) }
        if !isEmpty, !isReloaded { sentences.append(LocalizedStringResource("Carnelian could not load the peer again, so this page may show old values.", comment: "Last sentence of a notice after a change to a peer.")) }
        return sentences
    }
}
