import Foundation
import NetBirdKit
import Observation

/// The policies of one session, and the way to change them. It also keeps the new ones that the server did not confirm.
@Observable final class PolicyStore: LockObserving {
    let repository: PolicyRepository
    private let records: RecordStore<Policy>
    private let checkRecords: RecordStore<PostureCheck>
    /// Gone when the user wanted to delete them, from the list or from a page. Both can be on screen.
    private(set) var deletedIDs: Set<Policy.ID> = []
    /// Those of them where the server confirmed this deletion. Somebody else can have been faster with the others.
    private(set) var confirmedDeletions: Set<Policy.ID> = []
    let lost = LostAttempts<Policy>(name: \.name)

    init(session: ServerSession) {
        let repository = PolicyRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .policies) { () async throws(APIError) in try await repository.policies() }
        // The server has them under the same permission.
        checkRecords = RecordStore(session: session, area: .policies) { () async throws(APIError) in try await repository.postureChecks() }
        session.reads.watch(self)
    }

    func appDidLock() { lost.clear() }

    var list: ModelList<Policy>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var isLoading: Bool { records.isLoading }

    /// Lost policies with one of `names` are not counted as news, the caller says it itself.
    @discardableResult func load(quietFor names: Set<String> = []) async -> Bool {
        let hasLoaded = await records.load()
        if hasLoaded, let list { lost.settle(list, quietFor: names) }
        return hasLoaded
    }
    /// The list right before something is sent.
    func fetch(with repository: PolicyRepository, quietFor names: Set<String>) async throws(APIError) -> ModelList<Policy> {
        let list = try await records.fetch { () async throws(APIError) in try await repository.policies() }
        lost.settle(list, quietFor: names)
        return list
    }
    /// Also in place of an older entry.
    func add(_ policy: Policy) { records.add(policy) }
    /// `isConfirmed` if the server answered this deletion with a yes.
    func forget(_ id: Policy.ID, isConfirmed: Bool) {
        deletedIDs.insert(id)
        if isConfirmed { confirmedDeletions.insert(id) }
        records.forget(id)
        lost.forget(id)
    }

    /// Nil if the server did not confirm it. `list` is from right before.
    func create(_ draft: PolicyDraft, before list: ModelList<Policy>, with repository: PolicyRepository) async throws(PolicyWriteError) -> Policy? {
        guard let policy = try await lost.create(draft.name, before: list, id: \.id, { () async throws(PolicyWriteError) in try await repository.create(draft) }) else { return nil }
        records.add(policy)
        return policy
    }

    /// New ones that may be those the server did not confirm, as long as they are there.
    var lostPolicies: [Policy] { (list?.items ?? []).filter { lost.ids.contains($0.id) }.sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) } }

    /// For their names.
    var checks: ModelList<PostureCheck>? { checkRecords.list }
    var checksProblem: APIError? { checkRecords.problem }
    @discardableResult func loadChecks() async -> Bool { await checkRecords.load() }
}

/// What this user may do with policies on this server. The rest is not shown at all.
struct PolicyRights {
    let creates, changes, deletes: Bool

    init(_ session: ServerSession) {
        creates = session.allows(.create, .policies)
        changes = session.allows(.update, .policies)
        deletes = session.allows(.delete, .policies)
    }
}

/// What is left to say after a policy was not switched or deleted as wanted.
struct PolicyNotice {
    enum Reason: Equatable {
        /// `isReloaded` tells whether the policies on screen are from after the change.
        case unknown(isReloaded: Bool)
        /// Nothing was done.
        case error(APIError)
        /// Not in the list. `isUnknown` if the change may have worked before.
        case gone(isUnknown: Bool)
        /// Somebody else changed it into one that the app must not write.
        case notSafe(PolicyLimit?)
        /// Somebody else changed it, and the new version did not come.
        case changedUnseen
        /// It is on or off as wanted, but other than the user saw it. `changes` are the lines that say how.
        case differs(bySomebodyElse: Bool, changes: [LocalizedStringResource])
        /// The answer could not be read, so nothing was sent.
        case unchecked
    }

    let act: PolicyQuestions.Act
    let name: String
    let reason: Reason

    var title: LocalizedStringResource {
        let name = name.withBreakPoints
        switch reason {
        case .differs:
            return act == .switchOff
                ? LocalizedStringResource("“\(name)” is off, but it has changed", comment: "Title of a notice after a policy was switched off. The placeholder is its name. What changed follows.")
                : LocalizedStringResource("“\(name)” is on, but it has changed", comment: "Title of a notice after a policy was switched on. The placeholder is its name. What changed follows.")
        case .unknown, .gone(isUnknown: true):
            return LocalizedStringResource("Result unknown for “\(name)”", comment: "Title of a notice. A policy was changed, switched or deleted, but no answer came back. The placeholder is its name.")
        default: break
        }
        return switch act {
        case .switchOn: LocalizedStringResource("“\(name)” was not switched on", comment: "Title of a notice. The placeholder is the name of a policy. The reason follows.")
        case .switchOff: LocalizedStringResource("“\(name)” was not switched off", comment: "Title of a notice. The placeholder is the name of a policy. The reason follows.")
        case .delete: LocalizedStringResource("“\(name)” was not deleted", comment: "Title of a notice. The placeholder is the name of a policy. The reason follows.")
        }
    }

    var sentences: [LocalizedStringResource] {
        switch reason {
        case .unknown(isReloaded: true): [LocalizedStringResource("The server did not confirm the change. Carnelian loaded the policies again, so you see what the server has now.", comment: "Notice after a policy was switched or deleted.")]
        case .unknown(isReloaded: false): [LocalizedStringResource("The server did not confirm the change, so it may have worked or not. Carnelian could not load the policies again, so you may see old values.", comment: "Notice after a policy was switched or deleted.")]
        case .gone: [LocalizedStringResource("Carnelian does not find it on the server any more. Someone may have deleted it.", comment: "Notice below “… was not switched on”. 'It' is a policy.")]
        case .notSafe(let limit): [LocalizedStringResource("Someone else changed the policy, and Carnelian cannot switch it safely now.", comment: "Notice below “… was not switched on”.")] + (limit.map { [PolicyText.reason($0)] } ?? [])
        case .changedUnseen: [LocalizedStringResource("Someone else changed the policy, so Carnelian sent nothing. It could not load the new version. Load the policies again and look at it first.", comment: "Notice below “… was not switched on”.")]
        case .differs(let isSomebodyElse, let changes):
            [isSomebodyElse
                ? LocalizedStringResource("Someone else has already switched it, and changed something in it.", comment: "Notice below “… is on, but it has changed”. 'It' is a policy.")
                : LocalizedStringResource("The server does not have everything as you saw it.", comment: "Notice below “… is on, but it has changed”. The server may have left something out.")]
                + (changes.isEmpty ? [] : [PolicyText.different] + changes)
        case .unchecked: [LocalizedStringResource("Carnelian could not check the policy, so it changed nothing. Try again.", comment: "Notice below “… was not switched on”.")]
        case .error(.rejected): quote == nil ? [] : [LocalizedStringResource("The server gave this reason:", comment: "Below a title such as 'The group was not deleted'. The server's own words follow.")]
        case .error(.notFound): [LocalizedStringResource("The server did not find the policy, although it is still in the list. Try again.", comment: "Notice below “… was not switched on”.")]
        case .error(let error): [ErrorText(error).advice]
        }
    }

    var quote: String? { if case .error(let error) = reason { ErrorText(error).quote } else { nil } }
}

/// Switching and deleting, for the list and for the page of one policy.
@Observable final class PolicyModel {
    /// The open question.
    var question: ChangeWarning?
    /// It speaks about the list from when it came up. Every newer one, wherever it was loaded, ends it.
    var notice: PolicyNotice? { shown?.version == policies.version ? shown?.notice : nil }
    private var shown: (version: Int, notice: PolicyNotice)?
    /// Counts the notices, because the same one can come up again.
    private(set) var noticeCount = 0
    var deletedIDs: Set<Policy.ID> { policies.deletedIDs }
    /// A question is on its way, or a change that needs none.
    private(set) var isWorking = false
    var isBusy: Bool { isWorking || question != nil }
    /// Whether the form of the same page is open or on its way, see `PolicyFormSheet.takeTurns`.
    @ObservationIgnored var hasForm: () -> Bool = { false }

    /// How often the list or page came on screen without going. Counted, because SwiftUI may tell of the new one before the old.
    @ObservationIgnored private var appearances = 1
    @ObservationIgnored private var hasAppeared = false
    @ObservationIgnored private let policies: PolicyStore
    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let peers: PeerStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges
    @ObservationIgnored private let ownAddresses: () -> Set<String>

    /// The session itself is not kept. Read-only mode can change while the page is open, and then this one is old.
    init(policies: PolicyStore, groups: GroupStore, peers: PeerStore, session: ServerSession, ownAddresses: @escaping () -> Set<String> = DeviceAddresses.tunnels) {
        self.policies = policies
        self.groups = groups
        self.peers = peers
        reads = session.reads
        changes = session.changes
        self.ownAddresses = ownAddresses
    }

    /// Nil also when somebody else deleted it.
    func policy(_ id: Policy.ID) -> Policy? { policies.list?.items.first { $0.id == id } }
    var names: PolicyNames { PolicyNames(groups: groups.list, peers: peers.list) }

    func refresh() async {
        await policies.load()
        await groups.load()
        await peers.load()
        await policies.loadChecks()
    }

    // MARK: On screen

    func appeared() {
        // The first one is counted from the start.
        if hasAppeared { appearances += 1 }
        hasAppeared = true
    }

    func disappeared() { appearances = max(0, appearances - 1) }

    /// Whether the user can see a notice or a question here. If not, the result goes where the notes after a lock go.
    private var isShown: Bool { !reads.isOver && appearances > 0 }

    private func show(_ reason: PolicyNotice.Reason, _ act: PolicyQuestions.Act, _ policy: Policy) {
        guard isShown else { return }
        shown = (policies.version, PolicyNotice(act: act, name: policy.displayName, reason: reason))
        noticeCount += 1
    }

    // MARK: What the user may do

    /// Switching on or off, or nil. `session` is always the current one of the screen, here and below.
    func offeredSwitch(_ policy: Policy, _ session: ServerSession) -> PolicyQuestions.Act? {
        guard PolicyRights(session).changes, let draft = PolicyDraft(policy) else { return nil }
        return draft.isEnabled ? .switchOff : .switchOn
    }

    func offersDeleting(_ session: ServerSession) -> Bool { PolicyRights(session).deletes }

    // MARK: Asking

    /// `wanted` is what the button said. The policy can have changed since it was drawn.
    /// Switches on at once if that only allows something. Everything else asks first.
    func switchPolicy(_ id: Policy.ID, _ wanted: PolicyQuestions.Act, _ session: ServerSession) async {
        await work {
            guard let policy = policy(id), let act = offeredSwitch(policy, session), act == wanted else { return }
            if act == .switchOn, PolicyDraft(policy)?.action == "accept" { return await run(act, policy) }
            // Before switching on, the policy stays the one the user saw. If it is another one by now, the server's answer says so.
            let isCurrent = act == .switchOn ? true : await policies.load()
            guard let (now, facts) = await facts(id, isPolicyCurrent: isCurrent) else { return }
            guard offeredSwitch(now, session) == act else {
                if let limit = now.limit { show(.notSafe(limit), act, now) }
                return
            }
            ask(act, now, facts)
        }
    }

    func askToDelete(_ id: Policy.ID, _ session: ServerSession) async {
        await work {
            guard offersDeleting(session) else { return }
            let isCurrent = await policies.load()
            guard let (policy, facts) = await facts(id, isPolicyCurrent: isCurrent) else { return }
            ask(.delete, policy, facts)
        }
    }

    private func work(_ body: () async -> Void) async {
        guard !isBusy, !hasForm() else { return }
        isWorking = true
        // Somebody tapped here just now.
        appearances = max(1, appearances)
        // About the last attempt. If the next one fails the same way, that has to be seen.
        shown = nil
        await body()
        isWorking = false
    }

    private func ask(_ act: PolicyQuestions.Act, _ policy: Policy, _ facts: PolicyQuestions.Facts) {
        // It would come up over another page.
        guard isShown, !hasForm() else { return }
        question = PolicyQuestions.ask(act, policy, facts) { [self] in await run(act, policy) }
    }

    /// Nil if there is nobody to ask any more, or no policy.
    /// `seen` is the policy as the user saw it, if somebody else changed it since.
    private func facts(_ id: Policy.ID, isPolicyCurrent: Bool, since seen: Policy? = nil) async -> (Policy, PolicyQuestions.Facts)? {
        let hasGroups = await groups.load(), hasPeers = await peers.load()
        if let seen { await loadChecks(for: seen, self.policy(id)) }
        guard !reads.isOver, let policy = policy(id) else { return nil }
        let isCurrent = isPolicyCurrent && hasGroups && hasPeers
        let device = names.ownDevice(in: policy.rules ?? [], list: peers.list, isCurrent: isCurrent, ownAddresses: ownAddresses())
        return (policy, PolicyQuestions.Facts(names: names, ownDevice: device, isCurrent: isCurrent, isPolicyCurrent: isPolicyCurrent, changes: seen.map { changes(from: $0, to: policy) }))
    }

    private func changes(from seen: Policy, to now: Policy, withState: Bool = true) -> [LocalizedStringResource] {
        PolicyText.changes(from: seen, to: now, names, checks: policies.checks, withState: withState)
    }

    /// Their names, if they are not the same in both.
    private func loadChecks(for seen: Policy, _ now: Policy?) async {
        if let now, seen.postureCheckIDs.map(Set.init) != now.postureCheckIDs.map(Set.init) { await policies.loadChecks() }
    }

    // MARK: Changing

    private func run(_ act: PolicyQuestions.Act, _ policy: Policy) async {
        await changes.run(act == .delete ? .policyDeletion : .policySwitch, isShown: { [weak self] in self?.isShown == true }) { deadline in
            let repository = policies.repository.limited(by: deadline)
            return act == .delete ? await delete(policy, with: repository) : await set(policy, act, with: repository)
        }
    }

    /// True if the policy is on or off as wanted.
    private func set(_ policy: Policy, _ act: PolicyQuestions.Act, with repository: PolicyRepository) async -> Bool {
        do throws(PolicyWriteError) {
            switch try await repository.setEnabled(policy, to: act == .switchOn) {
            case .saved(let saved):
                // Even if the list cannot be loaded now.
                policies.add(saved)
                await policies.load()
                // Nothing was sent if it was on already. Then it can be another one than the user saw.
                guard act == .switchOn, !saved.isSame(as: policy) else { return true }
                await showChanges(act, policy, saved, bySomebodyElse: true)
                return false
            case .conflict:
                await askAgain(act, policy)
                return false
            case .outcomeUnknown(let current?):
                policies.add(current)
                return await settle(policy, act, .unknown(isReloaded: true))
            case .outcomeUnknown(nil):
                guard await policies.load() else { break }
                return await settle(policy, act, .unknown(isReloaded: true))
            case .refused(let error):
                guard await policies.load() else { break }
                return await settle(policy, act, .error(error))
            }
            show(.unknown(isReloaded: false), act, policy)
        } catch {
            await explain(error, act, policy)
        }
        return false
    }

    /// The policy is loaded again. `reason` counts if it is not as wanted.
    private func settle(_ policy: Policy, _ act: PolicyQuestions.Act, _ reason: PolicyNotice.Reason) async -> Bool {
        guard let now = self.policy(policy.id) else {
            show(.gone(isUnknown: reason == .unknown(isReloaded: true)), act, policy)
            return false
        }
        guard now.isOn == (act == .switchOn) else {
            show(reason, act, now)
            return false
        }
        // The server can have dropped a posture check on the way, and then more is allowed than the user wanted.
        guard act == .switchOn, !now.isSame(as: policy) else { return true }
        await showChanges(act, policy, now, bySomebodyElse: false)
        return false
    }

    private func showChanges(_ act: PolicyQuestions.Act, _ seen: Policy, _ now: Policy, bySomebodyElse: Bool) async {
        await loadChecks(for: seen, now)
        // The title says that it is on or off.
        show(.differs(bySomebodyElse: bySomebodyElse, changes: changes(from: seen, to: now, withState: false)), act, now)
    }

    /// Nothing was sent.
    private func explain(_ error: PolicyWriteError, _ act: PolicyQuestions.Act, _ policy: Policy) async {
        let reason: PolicyNotice.Reason
        switch error {
        case .api(let error):
            if error.meansAnOldPage { await policies.load() }
            reason = error == .unexpectedResponse ? .unchecked : .error(error)
        case .notRepresentable:
            await policies.load()
            reason = .notSafe(self.policy(policy.id)?.limit)
        case .missing, .problems: reason = .unchecked
        }
        show(self.policy(policy.id) == nil ? .gone(isUnknown: false) : reason, act, policy)
    }

    /// Somebody else changed the policy. The user sees the new one and decides again.
    private func askAgain(_ act: PolicyQuestions.Act, _ policy: Policy) async {
        guard await policies.load() else { return show(.changedUnseen, act, policy) }
        guard let (now, facts) = await facts(policy.id, isPolicyCurrent: true, since: policy) else { return show(.gone(isUnknown: false), act, policy) }
        guard let draft = PolicyDraft(now) else { return show(.notSafe(now.limit), act, now) }
        guard draft.isEnabled != (act == .switchOn) else { return await showChanges(act, policy, now, bySomebodyElse: true) }
        ask(act, now, facts)
    }

    /// `policy` is the one in the question. True if it is gone.
    private func delete(_ policy: Policy, with repository: PolicyRepository) async -> Bool {
        let now: Policy
        do throws(APIError) {
            now = try await repository.policy(id: policy.id)
        } catch {
            return await explainDeletion(error, policy)
        }
        // The question said what these do, so it was about another policy.
        guard now.hasSameEffect(as: policy) else {
            policies.add(now)
            if let (now, facts) = await facts(policy.id, isPolicyCurrent: true, since: policy) { ask(.delete, now, facts) }
            return false
        }
        let problem: APIError
        do throws(APIError) {
            try await repository.delete(id: policy.id)
            policies.forget(policy.id, isConfirmed: true)
            await policies.load()
            return true
        } catch {
            problem = error
        }
        // It may be gone all the same, or somebody else was faster. Only the list can tell.
        let isListed = await policies.load() ? policies.list?.has(policy.id) : nil
        switch isListed {
        case false?:
            policies.forget(policy.id, isConfirmed: false)
            return true
        case true?: show(problem == .outcomeUnknown ? .unknown(isReloaded: true) : .error(problem), .delete, policy)
        case nil: show(problem.wasNotSent ? .error(problem) : .unknown(isReloaded: false), .delete, policy)
        }
        return false
    }

    /// The policy could not be looked at before, so nothing was sent. True if it is gone.
    private func explainDeletion(_ error: APIError, _ policy: Policy) async -> Bool {
        guard error == .notFound else {
            show(error.wasNotSent && error != .unreachable ? .error(error) : .unchecked, .delete, policy)
            return false
        }
        guard await policies.load() else {
            show(.unchecked, .delete, policy)
            return false
        }
        if self.policy(policy.id) != nil {
            show(.error(error), .delete, policy)
            return false
        }
        policies.forget(policy.id, isConfirmed: false)
        return true
    }
}

private extension Policy {
    /// What the question before a deletion speaks about.
    private struct Effect: Equatable {
        let action: String?
        let isOn, isBothWays: Bool?
        let groups: [Set<NetBirdGroup.ID>?]
        let resources: [Resource?]

        init(_ rule: Rule) {
            (action, isOn, isBothWays) = (rule.action, rule.isEnabled, rule.isBidirectional)
            groups = [rule.sourceGroupIDs, rule.destinationGroupIDs].map { $0.map(Set.init) }
            resources = [rule.sourceResource, rule.destinationResource]
        }
    }

    /// Whether it is on, what each rule does, and who is on both sides.
    func hasSameEffect(as other: Policy) -> Bool { isOn == other.isOn && rules?.map(Effect.init) == other.rules?.map(Effect.init) }
}

private extension APIError {
    /// Or the server let nobody in. Everything else can come after the server did it.
    var wasNotSent: Bool {
        switch self {
        case .readOnly, .deadlinePassed, .unreachable, .unauthorized, .forbidden, .certificateRejected, .certificateChanged, .clientCertificateRequired: true
        default: false
        }
    }
}

private extension Policy {
    /// Apart from the name, the description and whether it is on.
    func isSame(as other: Policy) -> Bool {
        guard let one = comparable, let other = other.comparable else { return false }
        return one == other
    }

    private var comparable: PolicyDraft? {
        guard var draft = PolicyDraft(self) else { return nil }
        (draft.name, draft.description, draft.isEnabled) = ("", "", true)
        draft.ports.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        if case .limited(let users) = draft.ssh { draft.ssh = .limited(users.mapValues { $0.sorted() }) }
        return draft
    }
}
