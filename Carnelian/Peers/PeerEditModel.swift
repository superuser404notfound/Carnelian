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

    /// What the server has of the changes that were sent. Only a fresh look at the peer can settle `unknown`.
    enum Saved: Equatable {
        case nothing
        /// These and nothing else, as the server writes them.
        case only([Field: JSONValue])
        case unknown

        var title: LocalizedStringResource {
            switch self {
            case .nothing:
                LocalizedStringResource("Nothing was saved", comment: "Error title above a form. The reason follows.")
            case .only(let values):
                LocalizedStringResource("Only this was saved: \(Self.list(values))", comment: "Title of a notice after a change to a peer. The placeholder is one or more new values, some of them with a label and a colon of their own. Example: 'Only this was saved: SSH access: Off'. The colon after 'saved' can be left out if the sentence still works.")
            case .unknown:
                LocalizedStringResource("The change may not have been saved completely.", comment: "Title of a notice after a change to a peer, a user, a group, a setup key or a policy.")
            }
        }

        private static func list(_ values: [Field: JSONValue]) -> String {
            Field.allCases.compactMap { field in
                switch values[field] {
                case .string(let text)?: text.withBreakPoints
                case .bool(let isOn)?: "\(String(localized: field.title)): \(String(localized: isOn.title))"
                default: nil
                }
            }.joined(separator: ", ")
        }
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
    /// Why the last attempt did not get through. What is on the server now, only `saved` says.
    private(set) var problem: APIError?
    private(set) var saved = Saved.nothing
    private(set) var isSaving = false
    /// Counts the attempts that left the form open, because two can end the same way.
    private(set) var attemptCount = 0
    /// Counts those of them that have something to show.
    private(set) var noticeCount = 0
    /// Counts the attempts that stopped for a new question: the look at the server found that something is taken away only now.
    private(set) var questionCount = 0
    var hasNotice: Bool { problem != nil || !conflicts.isEmpty || saved != .nothing }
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
    /// Decided once: the address of the peer can change while the form is open, the one of this device lags behind.
    @ObservationIgnored private let isThisDevice: Bool
    /// As it was when the form opened.
    @ObservationIgnored private let opened: Peer
    /// What was sent and refused, and may be on the server all the same. None of it is somebody else's change.
    @ObservationIgnored private var sent: [Field: [JSONValue]] = [:]
    /// The look at the server found something new to ask. `questionCount` says so only once a yes can be taken.
    @ObservationIgnored private var asksAgain = false
    /// Whether the last reload brought the page behind the form something new.
    @ObservationIgnored private var isReloaded = true
    @ObservationIgnored private let reload: () async -> ModelList<Peer>?
    @ObservationIgnored private let changes: ConfirmedChanges
    /// Whether the page is still there. After a lock nobody sees the report.
    @ObservationIgnored private let isShown: () -> Bool

    /// `reload` gives all peers as the server has them now, or nil if it did not answer or the session is over.
    init(
        peer: Peer,
        groups: ModelList<NetBirdGroup>?,
        repository: PeerRepository,
        policies: ModelList<Policy>? = nil,
        groupsProblem: APIError? = nil,
        ownAddresses: Set<String> = [],
        changes: ConfirmedChanges = ConfirmedChanges(),
        isShown: @escaping () -> Bool = { true },
        reload: @escaping () async -> ModelList<Peer>? = { nil }
    ) {
        original = peer
        opened = peer
        self.repository = repository
        isThisDevice = PeerQuestions.isThisDevice(peer, ownAddresses)
        self.reload = reload
        self.changes = changes
        self.isShown = isShown
        self.groupsProblem = groupsProblem
        surroundings = PeerSurroundings(groups: groups, policies: policies)
        self.groups = (groups?.items ?? []).sorted {
            $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id)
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
        // While the result is unknown, going back to the old values can be a change, too. Saving finds out.
        return conflicts.isEmpty ? (hasChanges || saved == .unknown) && invalid.isEmpty : conflicts.allSatisfy { choices[$0.field] != nil }
    }

    /// The server refuses to change the group All.
    func setMembership(in group: NetBirdGroup, _ isMember: Bool) {
        guard groupsBefore != nil, !group.isAll else { return }
        if isMember { groupIDs.insert(group.id) } else { groupIDs.remove(group.id) }
    }

    // MARK: Asking

    /// The question before `save()`, or nil if nothing in the changes can take access away.
    /// A new name can: NetBird 0.86.0 changes the DNS name with it. The question is always a new one.
    func warning() -> ChangeWarning? {
        let edits = edits
        var risks = PeerQuestions.Risks()
        risks.isRenamed = edits[Field.name.rawValue] != nil
        // Renamed by somebody else meanwhile, and the DNS name that came with the form went too.
        if original.name == opened.name, let old = original.dnsLabel, !old.isEmpty { risks.oldDNSName = old }
        if edits[Field.ip.rawValue] != nil { risks.addresses.append((original.ip ?? "", Self.trimmed(ip))) }
        if edits[Field.ipv6.rawValue] != nil { risks.addresses.append((original.ipv6 ?? "", Self.trimmed(ipv6))) }
        risks.switchesOffSSH = edits[Field.ssh.rawValue] == .bool(false)
        risks.switchesOnLoginExpiration = edits[Field.loginExpiration.rawValue] == .bool(true)
        risks.switchesOnInactivityExpiration = edits[Field.inactivityExpiration.rawValue] == .bool(true)
        if let groupsBefore { risks.leaves = groupsBefore.subtracting(groupIDs) }
        guard !risks.isEmpty else { return nil }
        return PeerQuestions.save(original, risks: risks, surroundings: surroundings, isThisDevice: isThisDevice) { [self] in await save() }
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
        asksAgain = false
        problem = nil
        await changes.run(.peer, isShown: isShown) { deadline in
            await send(with: repository.limited(by: deadline))
            if report == nil, problem?.meansAnOldPage == true { isReloaded = await reload() != nil }
            return report?.isEmpty == true
        }
        isSaving = false
        guard report == nil else { return }
        if asksAgain { questionCount += 1 }
        attemptCount += 1
        // Saving can also just find out what the server has, and then the user is asked again.
        if hasNotice { noticeCount += 1 }
    }

    private func send(with repository: PeerRepository) async {
        if saved == .unknown {
            let asked = Set(edits.keys)
            do throws(APIError) {
                settle(with: try await repository.peer(id: original.id))
            } catch {
                problem = error
                return
            }
            // Something is a change only now, for example the old address. The user was not asked about that.
            guard asked.isSuperset(of: edits.keys) else {
                asksAgain = true
                return
            }
        }

        let edits = edits
        var isUnknown = false
        if !edits.isEmpty {
            do throws(APIError) {
                switch try await repository.save(original, edits: edits, overwrite: false) {
                case .saved(let peer): original = peer
                case .conflict(let found):
                    conflicts = found
                    // The server's data did not fit the form, and it does not say which part.
                    if found.isEmpty { problem = .unexpectedResponse }
                    return
                case .outcomeUnknown: isUnknown = true
                case .refused(let error):
                    guard await hasEverything(of: edits) else {
                        problem = error
                        return
                    }
                }
            } catch {
                problem = error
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
                        problem = error
                        return
                    }
                    groupResult = GroupChangeResult(changed: [], failed: all, stoppedBy: error)
                }
            }
        }
        report = makeReport(isUnknown: isUnknown, groupResult: groupResult, reloaded: await reload())
    }

    /// Whether a refused change is on the server all the same. NetBird 0.86.0 saves a new address first. If it then
    /// refuses another field, the address stays changed.
    private func hasEverything(of edits: [String: JSONValue]) async -> Bool {
        for field in fields {
            if let value = edits[field.rawValue] { sent[field, default: []].append(value) }
        }
        saved = .unknown
        let now = await reload()
        isReloaded = now != nil
        guard let now = now?.items.first(where: { $0.id == original.id }) else { return false }
        settle(with: now)
        return self.edits.isEmpty
    }

    /// Takes over what the user sent and the server has. Anything else that is new there is still a conflict.
    private func settle(with now: Peer) {
        guard case .object(var raw) = original.raw else { return }
        var only: [Field: JSONValue] = [:]
        for (field, values) in sent {
            let value = Self.value(of: field, in: now)
            // The others were not saved. If one is there later, somebody else did that.
            let saved = value.map { value in values.filter { Self.isSame($0, value) } } ?? []
            sent[field] = saved
            guard let value, !saved.isEmpty else { continue }
            if let edit = edit(field), Self.isSame(edit, value) { enter(value, in: field) }
            raw[field.rawValue] = value
            if Self.value(of: field, in: opened).map({ Self.isSame($0, value) }) != true { only[field] = value }
        }
        if let peer = Peer(raw: .object(raw)) { original = peer }
        saved = only.isEmpty ? .nothing : .only(only)
    }

    /// The server writes an address its own way.
    private static func isSame(_ one: JSONValue, _ other: JSONValue) -> Bool {
        if case .string(let one) = one, case .string(let other) = other, let address = DeviceAddresses.normalized(one) {
            return address == DeviceAddresses.normalized(other)
        }
        return one == other
    }

    /// For the page behind the form once it is closed. Nil if there is nothing to say.
    var closingReport: PeerSaveReport? {
        // The page says itself that the latest load failed. But no new form may open with old values.
        report ?? (saved == .nothing && isReloaded ? nil : PeerSaveReport(isReloaded: isReloaded, saved: saved))
    }

    private func makeReport(isUnknown: Bool, groupResult: GroupChangeResult?, reloaded: ModelList<Peer>?) -> PeerSaveReport {
        var report = PeerSaveReport(isReloaded: reloaded != nil, isUnknown: isUnknown)
        guard let groupResult, let groupsBefore else { return report }
        let tried = groupResult.failed + groupResult.unknown
        // What the server has now decides.
        let now = reloaded?.items.first { $0.id == original.id }?.groups.map { Set($0.map(\.id)) }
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
    /// Of a form that was closed after a refusal.
    var saved = PeerEditModel.Saved.nothing
    var notJoined: [String] = []
    var stillIn: [String] = []
    /// The change was sent, and nobody knows what came of it.
    var unknownGroups: [String] = []
    /// The peer stays in `stillIn` because it did not get into all of the new groups.
    var isHeldBack = false
    var stoppedBy: APIError?

    fileprivate var hasGroups: Bool { !notJoined.isEmpty || !stillIn.isEmpty || !unknownGroups.isEmpty }
    /// Everything worked as wanted.
    var isEmpty: Bool { !isUnknown && !hasGroups && saved == .nothing }

    var title: LocalizedStringResource {
        if saved != .nothing { return saved.title }
        return isUnknown || notJoined.isEmpty && stillIn.isEmpty ? ErrorText(.outcomeUnknown).title : LocalizedStringResource("Not all groups were changed", comment: "Title of a notice after changing the groups of a peer.")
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
                    ? LocalizedStringResource("It stays in: \(PeerQuestions.names(stillIn)). It leaves groups only after it has joined all the new ones.", comment: "Notice after changing the groups of a peer. 'It' is the peer. The placeholder is one or more names of groups.")
                    : LocalizedStringResource("This peer is still in: \(PeerQuestions.names(stillIn)).", comment: "Notice after changing the groups of a peer. The placeholder is one or more names of groups.")
            )
        }
        if let stoppedBy { sentences.append(ErrorText(stoppedBy).advice) }
        if !isEmpty, !isReloaded { sentences.append(LocalizedStringResource("Carnelian could not load the peer again, so this page may show old values.", comment: "Last sentence of a notice after a change to a peer.")) }
        return sentences
    }
}
