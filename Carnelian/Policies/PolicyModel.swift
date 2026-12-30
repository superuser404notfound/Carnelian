import Foundation
import NetBirdKit
import Observation

/// The policies of one session, and the way to change them.
final class PolicyStore {
    let repository: PolicyRepository
    private let records: RecordStore<Policy>
    private let checkRecords: RecordStore<PostureCheck>

    init(session: ServerSession) {
        let repository = PolicyRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .policies) { () async throws(APIError) in try await repository.policies() }
        // The server has them under the same permission.
        checkRecords = RecordStore(session: session, area: .policies) { () async throws(APIError) in try await repository.postureChecks() }
    }

    var list: ModelList<Policy>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var isLoading: Bool { records.isLoading }

    @discardableResult func load() async -> Bool { await records.load() }
    /// Also in place of an older entry.
    func add(_ policy: Policy) { records.add(policy) }
    func forget(_ id: Policy.ID) { records.forget(id) }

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
        case gone
        /// Somebody else changed it into one that the app must not write.
        case notSafe(PolicyLimit?)
        /// Somebody else changed it, and the new version did not come.
        case changedUnseen
        /// Somebody else changed it, and it is on or off already.
        case changedAlready
        /// The answer could not be read, so nothing was sent.
        case unchecked
    }

    let act: PolicyQuestions.Act
    let name: String
    let reason: Reason

    var title: LocalizedStringResource {
        let name = name.withBreakPoints
        if case .unknown = reason { return LocalizedStringResource("Result unknown for “\(name)”", comment: "Title of a notice. A policy was switched or deleted, but no answer came back. The placeholder is its name.") }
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
        case .changedAlready: [LocalizedStringResource("Someone else has already done it and changed the policy too. You see how it is now.", comment: "Notice below “… was not switched on”. Somebody else switched the policy at the same time.")]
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
    private(set) var deletedIDs: Set<Policy.ID> = []
    /// A question is on its way, or a change that needs none.
    private(set) var isWorking = false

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

    private func show(_ reason: PolicyNotice.Reason, _ act: PolicyQuestions.Act, _ policy: Policy) {
        guard !reads.isOver else { return }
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

    /// Switches on at once if that only allows something. Everything else asks first.
    func switchPolicy(_ id: Policy.ID, _ session: ServerSession) async {
        await work {
            guard let policy = policy(id), let act = offeredSwitch(policy, session) else { return }
            if act == .switchOn, PolicyDraft(policy)?.action == "accept" { return await run(act, policy) }
            // Before switching on, the policy stays the one the user saw. If it is another one by now, the server's answer says so.
            let isCurrent = act == .switchOn ? true : await policies.load()
            guard let (now, facts) = await facts(id, isCurrent: isCurrent) else { return }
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
            guard let (policy, facts) = await facts(id, isCurrent: isCurrent) else { return }
            ask(.delete, policy, facts)
        }
    }

    private func work(_ body: () async -> Void) async {
        guard !isWorking, question == nil else { return }
        isWorking = true
        // About the last attempt. If the next one fails the same way, that has to be seen.
        shown = nil
        await body()
        isWorking = false
    }

    private func ask(_ act: PolicyQuestions.Act, _ policy: Policy, _ facts: PolicyQuestions.Facts) {
        question = PolicyQuestions.ask(act, policy, facts) { [self] in await run(act, policy) }
    }

    /// Nil if there is nobody to ask any more, or no policy.
    private func facts(_ id: Policy.ID, isCurrent: Bool, changed: [String] = []) async -> (Policy, PolicyQuestions.Facts)? {
        let hasGroups = await groups.load(), hasPeers = await peers.load()
        if changed.contains("source_posture_checks") { await policies.loadChecks() }
        guard !reads.isOver, let policy = policy(id) else { return nil }
        let isCurrent = isCurrent && hasGroups && hasPeers
        let device = names.ownDevice(in: policy.rules ?? [], list: peers.list, isCurrent: isCurrent, ownAddresses: ownAddresses())
        return (policy, PolicyQuestions.Facts(names: names, ownDevice: device, isCurrent: isCurrent, checks: policies.checks, changed: changed))
    }

    // MARK: Changing

    private func run(_ act: PolicyQuestions.Act, _ policy: Policy) async {
        await changes.run(act == .delete ? .policyDeletion : .policySwitch, isShown: { [reads] in !reads.isOver }) { deadline in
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
                return true
            case .conflict(let fields):
                await askAgain(act, policy, fields.map(\.field))
                return false
            case .outcomeUnknown(let current?):
                policies.add(current)
                return settle(policy, act, .unknown(isReloaded: true))
            case .outcomeUnknown(nil):
                guard await policies.load() else { break }
                return settle(policy, act, .unknown(isReloaded: true))
            case .refused(let error):
                guard await policies.load() else { break }
                return settle(policy, act, .error(error))
            }
            show(.unknown(isReloaded: false), act, policy)
        } catch {
            await explain(error, act, policy)
        }
        return false
    }

    /// The policy is loaded again. `reason` counts if it is not as wanted.
    private func settle(_ policy: Policy, _ act: PolicyQuestions.Act, _ reason: PolicyNotice.Reason) -> Bool {
        guard let now = self.policy(policy.id) else {
            show(.gone, act, policy)
            return false
        }
        // The server can have dropped a posture check on the way, and then more is allowed than the user wanted.
        if act == .switchOff ? now.isOn == false : now.isOn == true && now.isSame(as: policy) { return true }
        show(reason, act, now)
        return false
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
        show(self.policy(policy.id) == nil ? .gone : reason, act, policy)
    }

    /// Somebody else changed the policy. The user sees the new one and decides again.
    private func askAgain(_ act: PolicyQuestions.Act, _ policy: Policy, _ changed: [String]) async {
        guard await policies.load() else { return show(.changedUnseen, act, policy) }
        guard let (now, facts) = await facts(policy.id, isCurrent: true, changed: changed) else { return show(.gone, act, policy) }
        guard let draft = PolicyDraft(now) else { return show(.notSafe(now.limit), act, now) }
        guard draft.isEnabled != (act == .switchOn) else { return show(.changedAlready, act, now) }
        ask(act, now, facts)
    }

    /// True if it is gone.
    private func delete(_ policy: Policy, with repository: PolicyRepository) async -> Bool {
        let problem: APIError
        do throws(APIError) {
            try await repository.delete(id: policy.id)
            deletedIDs.insert(policy.id)
            policies.forget(policy.id)
            await policies.load()
            return true
        } catch {
            problem = error
        }
        // It may be gone all the same, or somebody else was faster. Only the list can tell.
        let isListed = await policies.load() ? policies.list?.has(policy.id) : nil
        switch isListed {
        case false?:
            deletedIDs.insert(policy.id)
            return true
        case true?: show(problem == .outcomeUnknown ? .unknown(isReloaded: true) : .error(problem), .delete, policy)
        case nil: show(problem.wasNotSent ? .error(problem) : .unknown(isReloaded: false), .delete, policy)
        }
        return false
    }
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
