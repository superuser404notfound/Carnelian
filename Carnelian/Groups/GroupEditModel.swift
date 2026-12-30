import Foundation
import NetBirdKit
import Observation

/// One showing of the form for a group, new or not. It ends with a report once something may have changed on the server.
@Observable final class GroupEditModel: Identifiable {
    enum NameProblem: Equatable {
        case empty, taken
    }

    /// What the server has of the changes that were sent.
    enum Saved: Equatable {
        case nothing
        /// Some of them, also from an earlier attempt, but not all.
        case some
        /// Only a fresh look can settle it.
        case unknown
        /// The server did not confirm the new group, and its list does not have it.
        case notThere
    }

    var name: String
    var memberIDs: Set<Peer.ID>

    /// The name that somebody else gave the group meanwhile. This attempt sent nothing, and the user picks one. What an
    /// earlier one saved, `saved` says.
    private(set) var otherName: String?
    /// Nil until the user has picked.
    var keepsOwnName: Bool?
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
    /// Not nil once the form has nothing left to do.
    private(set) var report: GroupSaveReport?
    /// The new group, once the server has confirmed it.
    private(set) var created: NetBirdGroup?

    /// For the choice. The ones that are in the group when the form opens come first.
    @ObservationIgnored let candidates: [GroupMember]
    /// Whether peers that are not in the group can be chosen at all.
    @ObservationIgnored let knowsPeers: Bool
    /// Why they cannot. Nil also when the user may not see any.
    @ObservationIgnored let peersProblem: APIError?
    @ObservationIgnored let skippedPeersNote: LocalizedStringResource?

    /// What the changes are compared with. Nil for a new group.
    private(set) var original: NetBirdGroup?
    private var membersBefore: Set<Peer.ID>
    /// By their IDs, because two can have the same one.
    private var takenNames: [NetBirdGroup.ID: String]
    @ObservationIgnored private let policies: ModelList<Policy>?
    /// The peers that have an address of this device.
    @ObservationIgnored private let ownPeers: Set<Peer.ID>
    /// As it was when the form opened.
    @ObservationIgnored private let nameWhenOpened: String?
    @ObservationIgnored private let membersWhenOpened: Set<Peer.ID>
    /// What was sent and not confirmed. If the server has it, that is not somebody else's change.
    @ObservationIgnored private var sent = GroupChange()
    /// What a look at the server found of that, in all attempts together and compared with how the form opened.
    @ObservationIgnored private var found = GroupChange()
    /// The look at the server found something new to ask. `questionCount` says so only once a yes can be taken.
    @ObservationIgnored private var asksAgain = false
    /// Whether the last reload brought the page behind the form something new.
    @ObservationIgnored private var isReloaded = true
    @ObservationIgnored private let repository: GroupRepository
    @ObservationIgnored private let changes: ConfirmedChanges
    /// Whether the page is still there. After a lock nobody sees the report.
    @ObservationIgnored private let isShown: () -> Bool
    @ObservationIgnored private let keep: (NetBirdGroup) -> Void
    @ObservationIgnored private let reload: () async -> ModelList<NetBirdGroup>?

    /// Without `group` the form makes a new one, and `keep` gets it. `reload` gives all groups as the server has them now,
    /// or nil if it did not answer or the session is over.
    init(
        group: NetBirdGroup? = nil,
        groups: [NetBirdGroup],
        peers: ModelList<Peer>?,
        peersProblem: APIError? = nil,
        repository: GroupRepository,
        policies: ModelList<Policy>? = nil,
        ownAddresses: Set<String> = [],
        changes: ConfirmedChanges = ConfirmedChanges(),
        isShown: @escaping () -> Bool = { true },
        keep: @escaping (NetBirdGroup) -> Void = { _ in },
        reload: @escaping () async -> ModelList<NetBirdGroup>? = { nil }
    ) {
        original = group
        name = group?.name ?? ""
        let before = Set(group?.allPeerIDs ?? [])
        nameWhenOpened = group?.name
        membersWhenOpened = before
        membersBefore = before
        memberIDs = before
        takenNames = Self.names(of: groups)
        let members = group.map { GroupMember.all(of: $0, peers: peers?.items ?? []) } ?? []
        candidates = members + GroupMember.sorted((peers?.items ?? []).filter { !before.contains($0.id) }.map(GroupMember.init))
        knowsPeers = peers != nil
        // An old list is better than none, and the page behind the form says that it is old.
        self.peersProblem = peers == nil ? peersProblem : nil
        skippedPeersNote = peers?.skippedNote
        ownPeers = Set((peers?.items ?? []).filter { PeerQuestions.isThisDevice($0, ownAddresses) }.map(\.id))
        self.policies = policies
        self.repository = repository
        self.changes = changes
        self.isShown = isShown
        self.keep = keep
        self.reload = reload
    }

    /// The peers show their groups, so they are loaded, too. Not tied to a page: it holds the form, and both hold the
    /// data of a session that may be over.
    static func reload(_ groups: GroupStore, _ peers: PeerStore) -> () async -> ModelList<NetBirdGroup>? {
        {
            guard await groups.load() else { return nil }
            await peers.load()
            return groups.list
        }
    }

    private static func names(of groups: [NetBirdGroup]) -> [NetBirdGroup.ID: String] {
        Dictionary(groups.map { ($0.id, $0.name ?? "") }) { first, _ in first }
    }

    // MARK: Changes

    var isNew: Bool { original == nil }
    /// The login or the integration gives the group its name, and would not find it again.
    var keepsName: Bool { original?.origin != nil }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Nil if it is as the server had it.
    private var newName: String? {
        let old = original?.name ?? ""
        return keepsName || name == old || trimmedName == old ? nil : trimmedName
    }

    /// Only what the user changed.
    var change: GroupChange {
        GroupChange(name: newName, adding: memberIDs.subtracting(membersBefore), removing: membersBefore.subtracting(memberIDs))
    }

    var hasChanges: Bool { change != GroupChange() }

    /// The server lets a second group have the same name by renaming, and one called All would count as the group All.
    var nameProblem: NameProblem? {
        guard isNew || newName != nil else { return nil }
        if trimmedName.isEmpty { return .empty }
        let isTaken = trimmedName == NetBirdGroup.nameOfAll || takenNames.contains { $0.key != original?.id && $0.value == trimmedName }
        return isTaken ? .taken : nil
    }

    var canSave: Bool {
        guard !isSaving else { return false }
        if otherName != nil { return keepsOwnName == false || keepsOwnName == true && nameProblem == nil }
        // While the result is unknown, going back to the old values can be a change, too. Saving finds out.
        return nameProblem == nil && (isNew || hasChanges || saved == .unknown)
    }

    // MARK: Asking

    /// The question before `save()`, or nil if nobody leaves the group. The question is always a new one.
    func warning() -> ChangeWarning? {
        let leaving = change.removing
        guard let original, !leaving.isEmpty else { return nil }
        return GroupQuestions.save(
            original, leaving: candidates.filter { leaving.contains($0.id) }.map(\.name), isLeftEmpty: memberIDs.isEmpty,
            policies: policies, isThisDevice: !ownPeers.isDisjoint(with: leaving)
        ) { [self] in await save() }
    }

    /// Takes over the chosen name. Afterwards a third one in the meantime is a conflict again and not overwritten.
    func resolve() {
        guard canSave, let otherName, let keepsOwnName else { return }
        rename(original: otherName)
        if !keepsOwnName { name = otherName }
        self.otherName = nil
        self.keepsOwnName = nil
    }

    private func rename(original name: String) {
        guard case .object(var raw)? = original?.raw else { return }
        raw["name"] = .string(name)
        if let group = NetBirdGroup(raw: .object(raw)) { original = group }
    }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile. Only the reload is a read and may bring nothing.
    func save() async {
        guard !isSaving, report == nil, nameProblem == nil else { return }
        isSaving = true
        asksAgain = false
        problem = nil
        let mayPageBeOld = saved == .unknown || !isReloaded
        await changes.run(.group, isShown: isShown) { deadline in
            let repository = repository.limited(by: deadline)
            if let original { await send(original, with: repository) } else { await create(with: repository) }
            // There is no page of a new group.
            let isPageOld = !isNew && problem?.meansAnOldPage == true
            if isPageOld { isReloaded = false }
            // The page behind the form has not seen yet what an earlier attempt did, even if nothing is left of it.
            if report == nil, mayPageBeOld || isPageOld, !isReloaded { isReloaded = await reload() != nil }
            return report?.isEmpty == true
        }
        isSaving = false
        guard report == nil else { return }
        if asksAgain { questionCount += 1 }
        attemptCount += 1
        if hasNotice { noticeCount += 1 }
    }

    private func send(_ original: NetBirdGroup, with repository: GroupRepository) async {
        var original = original
        if saved == .unknown {
            let asked = change.removing
            do throws(APIError) {
                guard settle(with: try await repository.group(id: original.id)) else { throw .unexpectedResponse }
            } catch {
                problem = error
                return
            }
            isReloaded = false
            // Somebody leaves only now, for example a peer that was added before. The user was not asked about that.
            guard asked.isSuperset(of: change.removing) else {
                asksAgain = true
                return
            }
            original = self.original ?? original
        }

        let change = change
        do throws(APIError) {
            switch try await repository.save(original, change: change, overwrite: false) {
            case .saved: report = GroupSaveReport(isReloaded: await reload() != nil)
            case .conflict(let found):
                // The name is the only field that can be in there.
                otherName = found.first?.theirs.flatMap { if case .string(let name) = $0 { name } else { nil } }
                if otherName == nil { problem = .unexpectedResponse }
            case .outcomeUnknown: report = GroupSaveReport(isReloaded: await reload() != nil, isUnknown: true)
            case .refused(let error): await lookAfterRefusal(of: change, error)
            }
        } catch {
            problem = error
        }
    }

    /// The server can fail after it saved.
    private func lookAfterRefusal(of change: GroupChange, _ error: APIError) async {
        sent = change
        saved = .unknown
        let now = await reload()
        isReloaded = now != nil
        if let now {
            takenNames = Self.names(of: now.items)
            if let group = now.items.first(where: { $0.id == original?.id }) {
                if settle(with: group), !hasChanges {
                    report = GroupSaveReport(isReloaded: true)
                    return
                }
            } else if now.skipped == 0 {
                // Gone, so nothing is left that could be saved. Otherwise it may be an entry that could not be read.
                saved = found == GroupChange() ? .nothing : .some
            }
        }
        problem = error
    }

    /// Takes over what was sent and is on the server, and says so in `saved`. A name from somebody else stays a conflict.
    /// False if the server does not show enough to compare everything. What is left stays unknown then.
    @discardableResult private func settle(with now: NetBirdGroup) -> Bool {
        if let name = sent.name, let current = now.name {
            if name == current {
                rename(original: name)
                found.name = name == nameWhenOpened ? nil : name
            }
            sent.name = nil
        }
        if let members = now.allPeerIDs.map(Set.init) {
            membersBefore.formUnion(sent.adding.intersection(members))
            membersBefore.subtract(sent.removing.subtracting(members))
            found.adding = membersBefore.subtracting(membersWhenOpened)
            found.removing = membersWhenOpened.subtracting(membersBefore)
            (sent.adding, sent.removing) = ([], [])
        }
        guard sent == GroupChange() else { return false }
        saved = found == GroupChange() ? .nothing : .some
        return true
    }

    private func create(with repository: GroupRepository) async {
        if saved == .unknown {
            // A second group is only made if the first attempt really came to nothing.
            guard let now = await reload() else { return }
            if find(in: now.items) { return }
            // With an entry that could not be read, only the server can tell. It refuses to make a second one.
            if now.skipped == 0 { saved = .nothing }
        } else {
            saved = .nothing
        }
        let name = trimmedName
        do throws(APIError) {
            switch try await repository.create(name: name, peerIDs: memberIDs.sorted()) {
            case .created(let group):
                created = group
                // Even if the list cannot be loaded now.
                keep(group)
                report = GroupSaveReport(isReloaded: await reload() != nil)
            case .outcomeUnknown:
                sent = GroupChange(name: name)
                saved = .unknown
                if let now = await reload(), !find(in: now.items), now.skipped == 0 { saved = .notThere }
            }
        } catch {
            problem = error
        }
    }

    /// Whether the group that the server did not confirm is there. It may still be from somebody else, so nobody calls it saved.
    private func find(in groups: [NetBirdGroup]) -> Bool {
        takenNames = Self.names(of: groups)
        guard let name = sent.name, groups.contains(where: { $0.name == name }) else { return false }
        report = GroupSaveReport(isReloaded: true, isUnknown: true, newName: name)
        return true
    }

    // MARK: What is left to say

    var hasNotice: Bool { problem != nil || otherName != nil || saved != .nothing }

    /// Above the form.
    var noticeTitle: LocalizedStringResource {
        switch saved {
        case .nothing: LocalizedStringResource("Nothing was saved", comment: "Error title above a form. The reason follows.")
        case .some: GroupSaveReport.savedInPart
        case .unknown: isNew ? GroupSaveReport.maybeCreated : LocalizedStringResource("The change may not have been saved completely.", comment: "Title of a notice after a change to a peer, a user, a group, a setup key or a policy.")
        case .notThere: LocalizedStringResource("The group is not on the server", comment: "Title of a notice in the form for a new group. The server did not confirm it, and the list does not have it.")
        }
    }

    var noticeSentences: [LocalizedStringResource] {
        switch saved {
        case .nothing, .some: []
        case .unknown: isNew ? [LocalizedStringResource("The server did not confirm the new group, and Carnelian could not find out whether it is there. If you save again, Carnelian checks the list first.", comment: "Notice in the form for a new group.")] : []
        case .notThere: [LocalizedStringResource("The server did not confirm the new group, and the list does not have it. You can try again.", comment: "Notice in the form for a new group.")]
        }
    }

    /// For the page behind the form once it is closed. Nil if there is nothing to say.
    var closingReport: GroupSaveReport? {
        if let report { return report }
        return switch saved {
        // Not worth a notice: the page says itself that the latest load failed. But no new form may open with old values.
        case .nothing, .notThere: isReloaded ? nil : GroupSaveReport(isReloaded: false)
        case .some: GroupSaveReport(isReloaded: isReloaded, isSavedInPart: true)
        case .unknown: GroupSaveReport(isReloaded: isNew ? false : isReloaded, isUnknown: true, newName: isNew ? sent.name : nil)
        }
    }
}

/// What is left to say after changes were sent.
struct GroupSaveReport: Equatable {
    /// Whether the page shows what the server had afterwards.
    var isReloaded: Bool
    var isUnknown = false
    /// Some of the changes are on the server, and the form was closed before the rest was.
    var isSavedInPart = false
    /// Of a new group that the server did not confirm.
    var newName: String?

    /// Everything worked as wanted.
    var isEmpty: Bool { !isUnknown && !isSavedInPart }

    static let maybeCreated = LocalizedStringResource("The group may have been created", comment: "Title of a notice after making a new group. The server did not confirm it.")

    static let savedInPart = LocalizedStringResource("Only some of your changes were saved", comment: "Title of a notice after a change to a user, a group or a policy.")

    var title: LocalizedStringResource {
        if isSavedInPart { return Self.savedInPart }
        return newName == nil ? ErrorText(.outcomeUnknown).title : Self.maybeCreated
    }

    var sentences: [LocalizedStringResource] {
        if isSavedInPart {
            return [
                isReloaded
                    ? LocalizedStringResource("This page shows what the server has now.", comment: "Notice on the page of a user or a group, after a change that was only saved in part.")
                    : LocalizedStringResource("Carnelian could not load the group again, so this page may show old values.", comment: "Notice on the page of a group, after a change that was only saved in part."),
            ]
        }
        return switch (newName, isReloaded) {
        case (let name?, true): [LocalizedStringResource("The server did not confirm the new group, but \(name.withBreakPoints) is in the list now. Open it and check its peers.", comment: "Notice above the list of groups. The placeholder is the name of a group.")]
        case (let name?, false): [LocalizedStringResource("The server did not confirm \(name.withBreakPoints), and Carnelian could not find out whether it is there. Pull down to load the list again.", comment: "Notice above the list of groups. The placeholder is the name of a new group.")]
        case (nil, true): [LocalizedStringResource("The server did not confirm the change. This page shows what it has now.", comment: "Notice on the page of a user, a group or a setup key after a change or a deletion.")]
        case (nil, false): [LocalizedStringResource("The server did not confirm the change, so it may have worked or not. Carnelian could not load the group again, so this page may show old values.", comment: "Notice on the page of a group after a change or a deletion.")]
        }
    }
}
