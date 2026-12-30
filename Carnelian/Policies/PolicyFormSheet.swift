import Foundation
import NetBirdKit
import Observation

/// What is left to say on the page of a policy after its form.
struct PolicySaveReport {
    let title: LocalizedStringResource
    let sentences: [LocalizedStringResource]

    static func different(_ wanted: Policy, _ now: Policy, _ names: PolicyNames, checks: ModelList<PostureCheck>?) -> PolicySaveReport {
        var lines = PolicyText.changes(from: wanted, to: now, names, checks: checks)
        for field in ["name", "description"] {
            let value = PolicyText.value(ofField: field, now, names, checks: checks)
            if String(localized: value) != String(localized: PolicyText.value(ofField: field, wanted, names, checks: checks)) { lines.append(PolicyText.pair(PolicyText.title(ofField: field), value)) }
        }
        return PolicySaveReport(
            title: LocalizedStringResource("“\(PolicyText.name(now))” is not as you saved it", comment: "Title of a notice on the page of a policy. The placeholder is its name. What is different follows."),
            sentences: [LocalizedStringResource("The server has something else than Carnelian sent. It may have left something out, or someone else changed the policy.", comment: "Below '“…” is not as you saved it'.")] + (lines.isEmpty ? [] : [PolicyText.different] + lines)
        )
    }
}

/// The way from the list to a new policy, and from its page to a change.
@Observable final class PolicyFormSheet {
    /// What it leaves to say stays on the page, however it was closed.
    var form: PolicyEditModel? {
        didSet {
            guard form == nil, let old = oldValue else { return }
            if old.isNew {
                if old.ending == nil { policies.lost.formClosed() }
            } else if let report = old.closingReport {
                notice = (policies.version, report)
                noticeCount += 1
            }
        }
    }
    /// Every newer list ends it.
    var report: PolicySaveReport? { notice?.version == policies.version ? notice?.report : nil }
    private var notice: (version: Int, report: PolicySaveReport)?
    private(set) var noticeCount = 0
    private(set) var isPreparing = false
    /// Whether the same page asks something, or is about to.
    @ObservationIgnored private var isAsking: () -> Bool = { false }

    @ObservationIgnored private let policies: PolicyStore
    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let peers: PeerStore
    @ObservationIgnored private let ownAddresses: () -> Set<String>

    init(policies: PolicyStore, groups: GroupStore, peers: PeerStore, ownAddresses: @escaping () -> Set<String> = DeviceAddresses.tunnels) {
        self.policies = policies
        self.groups = groups
        self.peers = peers
        self.ownAddresses = ownAddresses
    }

    /// SwiftUI shows only one sheet of a page. With the form and a question at once, the one that stays unseen would block the page.
    func takeTurns(with model: PolicyModel) {
        isAsking = { [weak model] in model?.isBusy == true }
        model.hasForm = { [weak self] in self.map { $0.isPreparing || $0.form != nil } ?? false }
    }

    static func offersEditing(_ policy: Policy, _ session: ServerSession) -> Bool { policy.limit == nil && PolicyRights(session).changes }

    /// Not without a list. The form starts with a fresh one and would not open.
    func offersNew(_ session: ServerSession) -> Bool { PolicyRights(session).creates && policies.list != nil }

    /// `session` is always the current one of the page, here and below.
    func startNew(_ session: ServerSession) async {
        guard PolicyRights(session).creates else { return }
        await open(session) {
            if self.policies.lost.isMissingSome {
                // The list can have the lost one now, and that is what to look at then.
                let lostBefore = self.policies.lost.ids
                await self.policies.load()
                guard self.policies.lost.ids == lostBefore else { return false }
            }
            return true
        } form: { self.model(nil, session) }
    }

    func edit(_ id: Policy.ID, _ session: ServerSession) async {
        guard PolicyRights(session).changes else { return }
        await open(session) {
            await self.policies.load()
            return true
        } form: {
            guard let policy = self.policies.list?.items.first(where: { $0.id == id }), Self.offersEditing(policy, session) else { return nil }
            return self.model(policy, session)
        }
    }

    private func open(_ session: ServerSession, _ prepare: () async -> Bool, form: () -> PolicyEditModel?) async {
        guard !isPreparing, self.form == nil, !isAsking() else { return }
        isPreparing = true
        defer { isPreparing = false }
        guard await prepare() else { return }
        await groups.load()
        await peers.load()
        await policies.loadChecks()
        guard !session.reads.isOver, self.form == nil, !isAsking() else { return }
        self.form = form()
    }

    private func model(_ policy: Policy?, _ session: ServerSession) -> PolicyEditModel? {
        // The page can go, and the form with it, without a lock.
        PolicyEditModel(policy, policies: policies, groups: groups, peers: peers, session: session, isShown: { [reads = session.reads, weak self] in !reads.isOver && self?.form != nil }, ownAddresses: ownAddresses)
    }
}
