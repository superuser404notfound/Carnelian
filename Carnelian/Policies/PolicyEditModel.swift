import Foundation
import NetBirdKit
import Observation

/// One showing of the form for a policy, new or not. Never sends a second time by itself.
@Observable final class PolicyEditModel: Identifiable {
    enum Kind {
        case groups, peer
        /// A network resource or an exit node. The form keeps one that is there and offers no other.
        case other
    }

    /// Who is on one side. What was chosen of another kind stays, but only `kind` counts.
    struct Side {
        var kind = Kind.groups
        var groupIDs: Set<NetBirdGroup.ID> = []
        var peerID: Peer.ID?
        var other: Resource?
    }

    /// What is on the server after an attempt that left the form open.
    enum Saved {
        case nothing
        /// Only a fresh look can settle it.
        case unknown
        /// The server did not confirm it, and does not have it so far.
        case notThere
        /// The same for a new policy, but one from before has the name.
        case taken
    }

    enum Ending {
        case saved(Policy.ID)
        /// The server did not confirm the new policy, but there are new ones with the name now, mostly one.
        case found([Policy])
        /// The server has something else than was sent.
        case differs(PolicySaveReport)
    }

    /// The user picks a side. Mostly one field.
    struct Conflict: Identifiable {
        let id: String
        let fields: Set<String>
        let title, mine, theirs: LocalizedStringResource
    }

    struct Choice: Identifiable, Equatable {
        let id, name: String
        /// False if the server has a list without it.
        let isListed: Bool
        /// The address of a peer, two can have the same name.
        var detail: String?
    }

    /// Why the last attempt did not get through.
    private enum Problem {
        case api(APIError)
        /// By name. Nothing was sent.
        case missingGroups([String]), missingChecks([String])
        /// The app cannot check whether what the policy got new is there.
        case unlistedGroups, unlistedChecks
        case gone, notSafe(PolicyLimit?), changedAgain, choices, unchecked
    }

    /// Not for the user to change.
    private(set) var action = ""
    private(set) var protocolName = ""
    private(set) var source = Side()
    private(set) var destination = Side()
    var isBidirectional = true
    /// As typed, see `PortsText`.
    var portsText = ""
    var isLimited = false
    /// Without an entry the user has not decided yet.
    private(set) var sshUsers: [NetBirdGroup.ID: SSHUsers] = [:]
    var checkIDs: Set<PostureCheck.ID> = []
    var name = ""
    var description = ""
    var isEnabled = true
    /// The ports of an SSH policy, which the form does not show, if the user chose them in a conflict. Otherwise the policy keeps its own.
    @ObservationIgnored private var chosenSSHPorts: [PortRange]?

    /// The peer or resource that had to go as the source, because SSH needs groups.
    private(set) var droppedSource: String?
    /// Groups whose SSH users went with them, by name.
    private(set) var droppedSSH: [NetBirdGroup.ID: String] = [:]

    private(set) var conflicts: [Conflict] = []
    /// By the ID of the conflict.
    var keepsOwn: [String: Bool] = [:]
    private var problem: Problem?
    private(set) var saved = Saved.nothing
    private(set) var isSaving = false
    /// Not nil once the form has nothing left to do.
    private(set) var ending: Ending?
    /// What to ask before anything is sent.
    private(set) var question: ChangeWarning?
    /// Counts the attempts that left the form open with something to say.
    private(set) var attemptCount = 0
    /// Counts those that stopped to ask.
    private(set) var questionCount = 0

    /// Nil for a new policy.
    private var original: Policy?
    /// What the changes are compared with.
    private var start: PolicyDraft
    /// The policy in the conflict, and what would become of it.
    @ObservationIgnored private var different: (now: Policy, change: PolicyChange)?
    /// What may still arrive on the server after an answer that settled nothing, with the form at that moment.
    @ObservationIgnored private var sent: (draft: PolicyDraft, change: PolicyChange)?
    /// Whether the attempt that runs came to the point of sending.
    @ObservationIgnored private var isSending = false
    /// The ending of the attempt that runs. The form may go only once the attempt is over, or it would leave a note.
    @ObservationIgnored private var result: Ending?
    /// Names of what the lists have no more or never had.
    private var groupNames: [NetBirdGroup.ID: String] = [:]
    private var checkNames: [PostureCheck.ID: String] = [:]
    /// Every name this form tried for a new policy.
    @ObservationIgnored private var triedNames: Set<String> = []
    /// Lost policies that the list named before this form opened.
    @ObservationIgnored private let lostBefore: Set<Policy.ID>
    @ObservationIgnored private let policies: PolicyStore
    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let peers: PeerStore
    @ObservationIgnored private let changes: ConfirmedChanges
    @ObservationIgnored private let isShown: () -> Bool
    @ObservationIgnored private let ownAddresses: () -> Set<String>

    /// Nil for a policy that cannot be written.
    init?(
        _ original: Policy? = nil, policies: PolicyStore, groups: GroupStore, peers: PeerStore, session: ServerSession,
        isShown: @escaping () -> Bool, ownAddresses: @escaping () -> Set<String>
    ) {
        guard let start = original.map(PolicyDraft.init) ?? PolicyDraft() else { return nil }
        self.original = original
        self.start = start
        self.policies = policies
        self.groups = groups
        self.peers = peers
        lostBefore = policies.lost.ids
        changes = session.changes
        self.isShown = isShown
        self.ownAddresses = ownAddresses
        if let original { learnNames(original) }
        learnNames()
        fill(start)
    }

    private func learnNames(_ policy: Policy) {
        for member in PolicyNames.End.allCases.flatMap({ PolicyNames(groups: nil, peers: nil).side(policy.rules ?? [], $0).members }) where member.kind == .group { groupNames[member.id] = member.name }
    }

    private func learnNames() {
        for group in groups.list?.items ?? [] { groupNames[group.id] = group.displayName }
        for check in policies.checks?.items ?? [] { checkNames[check.id] = check.name }
    }

    private func fill(_ draft: PolicyDraft) {
        (action, protocolName) = (draft.action, draft.protocolName)
        source = Side(draft.source, other: source.other)
        destination = Side(draft.destination, other: destination.other)
        isBidirectional = draft.isBidirectional
        portsText = PortsText.text(draft.ports)
        if case .limited(let users) = draft.ssh {
            isLimited = true
            sshUsers = users.mapValues { $0.isEmpty ? .any : .only($0.joined(separator: ", ")) }
        } else {
            (isLimited, sshUsers) = (false, [:])
        }
        checkIDs = draft.postureCheckIDs
        (name, description, isEnabled) = (draft.name, draft.description, draft.isEnabled)
        (droppedSource, droppedSSH) = (nil, [:])
    }

    // MARK: The form

    var isNew: Bool { original == nil }
    private var isSSH: Bool { protocolName == PolicyDraft.sshProtocol }
    var showsSSH: Bool { isSSH }
    var showsPorts: Bool { protocolName == "tcp" || protocolName == "udp" }

    func choose(protocol new: String) {
        protocolName = new
        guard isSSH else { return droppedSource = nil }
        guard source.kind != .groups else { return }
        droppedSource = source.kind == .peer ? source.peerID.map(peerName) : source.other?.id
        // Groups that were chosen before the peer do not come back by themselves.
        (source.kind, source.groupIDs, source.peerID) = (.groups, [], nil)
        sshUsers = [:]
    }

    func side(_ end: PolicyNames.End) -> Side { end == .source ? source : destination }

    private func change(_ end: PolicyNames.End, _ body: (inout Side) -> Void) { if end == .source { body(&source) } else { body(&destination) } }

    /// SSH access needs groups as the source.
    func kinds(_ end: PolicyNames.End) -> [Kind] {
        guard end == .destination || !isSSH else { return [.groups] }
        return side(end).other == nil ? [.groups, .peer] : [.groups, .peer, .other]
    }

    func choose(_ kind: Kind, _ end: PolicyNames.End) { if kinds(end).contains(kind) { change(end) { $0.kind = kind } } }
    func choose(peer id: Peer.ID, _ end: PolicyNames.End) { change(end) { $0.peerID = id } }

    func toggle(group id: NetBirdGroup.ID, _ end: PolicyNames.End) {
        let isLeaving = side(end).groupIDs.contains(id)
        change(end) { if isLeaving { $0.groupIDs.remove(id) } else { $0.groupIDs.insert(id) } }
        guard end == .source else { return }
        droppedSource = nil
        let users = sshUsers.removeValue(forKey: id)
        droppedSSH[id] = isLeaving && isSSH && isLimited && users != nil ? groupName(id) : nil
    }

    func setUsers(_ users: SSHUsers, for id: NetBirdGroup.ID) { sshUsers[id] = users }

    /// Nil if the ports cannot be read. `canSave` knows what else is missing.
    private var draft: PolicyDraft? {
        guard case .success(let ports) = ports else { return nil }
        return draft(ports)
    }

    private var ports: Result<[PortRange], PortsText.Problem> { showsPorts ? PortsText.read(portsText) : .success([]) }
    var portsProblem: PortsText.Problem? { if case .failure(let problem) = ports { problem } else { nil } }

    private func draft(_ ports: [PortRange]) -> PolicyDraft {
        var draft = start
        if name != start.name { draft.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
        (draft.description, draft.isEnabled, draft.isBidirectional) = (description, isEnabled, isBidirectional)
        (draft.action, draft.protocolName) = (action, protocolName)
        // A policy that becomes one for SSH gets its port when it is sent.
        draft.ports = isSSH ? chosenSSHPorts ?? (start.protocolName == protocolName ? start.ports : []) : ports
        (draft.source, draft.destination) = (source.chosen, destination.chosen)
        // A group without a decision has no entry, and that is a problem of the draft.
        draft.ssh = isSSH && isLimited ? .limited(sshUsers.compactMapValues(\.names)) : .full
        draft.postureCheckIDs = checkIDs
        return draft
    }

    var problems: Set<PolicyDraft.Problem> { draft((try? ports.get()) ?? []).problems }
    var hasChanges: Bool { draft.map { !$0.isSame(as: start) } ?? true }

    var canSave: Bool {
        guard !isSaving, ending == nil else { return false }
        guard conflicts.isEmpty else { return conflicts.allSatisfy { keepsOwn[$0.id] != nil } }
        // While the result is unknown, going back to the old values can be a change, too.
        return portsProblem == nil && problems.isEmpty && (isNew || hasChanges || saved != .nothing)
    }

    /// Nil if the policy would let nobody in.
    var fullAccessNote: LocalizedStringResource? { action == "accept" && isEnabled ? PolicyText.fullAccessText : nil }
    var portsNote: LocalizedStringResource { portsText.allSatisfy(\.isWhitespace) ? PortsField.allPorts : PortsField.example }

    // MARK: Choices

    var names: PolicyNames { PolicyNames(groups: groups.list, peers: peers.list) }
    private func groupName(_ id: NetBirdGroup.ID) -> String { names.group(id) ?? groupNames[id] ?? id }
    private func peerName(_ id: Peer.ID) -> String { peers.list?.items.first { $0.id == id }?.displayName ?? id }

    var hasGroupList: Bool { groups.list != nil }
    var groupsNote: LocalizedStringResource? { groups.list?.skippedNote }
    var hasPeerList: Bool { peers.list != nil }
    var peersNote: LocalizedStringResource? { peers.list?.skippedNote }
    var canChooseChecks: Bool { policies.checks != nil }
    var checksNote: LocalizedStringResource? { policies.checks?.skippedNote }

    /// Also those that are not in the list, as long as the policy has them or they are chosen.
    func groupChoices(_ end: PolicyNames.End) -> [Choice] {
        let old: Set<String> = if case .groups(let ids) = end == .source ? start.source : start.destination { ids } else { [] }
        return Self.choices((groups.list?.items ?? []).map { ($0.id, $0.displayName) }, isWhole: hasGroupList, also: old.union(side(end).groupIDs), groupName)
    }

    func peerChoices(_ end: PolicyNames.End) -> [Choice] {
        let old: Set<String> = if case .resource(let id, "peer") = end == .source ? start.source : start.destination { [id] } else { [] }
        let addresses = Dictionary((peers.list?.items ?? []).map { ($0.id, $0.ip) }) { first, _ in first }
        return Self.choices((peers.list?.items ?? []).map { ($0.id, $0.displayName) }, isWhole: hasPeerList, also: old.union([side(end).peerID].compactMap(\.self)), peerName).map { choice in
            var choice = choice
            choice.detail = addresses[choice.id].flatMap(\.self)
            return choice
        }
    }

    var checkChoices: [Choice] {
        Self.choices((policies.checks?.items ?? []).map { ($0.id, $0.name ?? $0.id) }, isWhole: canChooseChecks, also: start.postureCheckIDs.union(checkIDs)) { checkNames[$0] ?? $0 }
    }

    /// Those that need SSH users.
    var sourceGroups: [Choice] { groupChoices(.source).filter { source.groupIDs.contains($0.id) } }

    private static func choices(_ list: [(id: String, name: String)], isWhole: Bool, also ids: Set<String>, _ name: (String) -> String) -> [Choice] {
        let listed = list.map { Choice(id: $0.id, name: $0.name, isListed: true) }
        return (listed + ids.subtracting(list.map(\.id)).map { Choice(id: $0, name: name($0), isListed: !isWhole) })
            .sorted { $0.name.isListed(before: $1.name) ?? ($0.id < $1.id) }
    }

    // MARK: Saving

    /// Asks first if it has to, see `question`. Goes through to the end, also when the app locks meanwhile.
    func save() async {
        guard canSave else { return }
        if !conflicts.isEmpty {
            resolve()
            guard problems.isEmpty, portsProblem == nil else {
                problem = .choices
                attemptCount += 1
                return
            }
        }
        guard let draft else { return }
        await run { await self.prepare(draft, with: $0) }
    }

    private func run(_ body: (PolicyRepository) async -> Void) async {
        guard !isSaving, ending == nil else { return }
        isSaving = true
        (problem, question, result, isSending) = (nil, nil, nil, false)
        await changes.run(isShown: isShown) { deadline in
            // Until it is settled, an attempt from before can still arrive.
            var isOpen = sent != nil
            if case .nothing = saved {} else { isOpen = true }
            await body(policies.repository.limited(by: deadline))
            let isDone = if case .saved? = result { true } else { false }
            return ConfirmedChanges.Note(change: isNew ? .newPolicy : .policy, isDone: isDone, isUnsent: !isDone && !isOpen && !isSending)
        }
        isSaving = false
        ending = result
        if ending != nil { return }
        if question != nil { questionCount += 1 } else { attemptCount += 1 }
    }

    /// Finds out what the draft would change right now, and asks or sends.
    private func prepare(_ draft: PolicyDraft, with repository: PolicyRepository) async {
        var now: Policy?, change: PolicyChange?
        if let original {
            let policy: Policy
            do throws(APIError) {
                policy = try await repository.policy(id: original.id)
            } catch {
                return problem = error == .notFound ? .gone : .api(error)
            }
            policies.add(policy)
            let draft = follow(policy) ? self.draft ?? draft : draft
            let original = self.original ?? original
            change = PolicyChange(draft, from: original, onto: policy)
            if let change, await showConflicts(change, policy) { return }
            guard change != nil else { return problem = .notSafe(policy.limit) }
            now = policy
        }
        let draft = self.draft ?? draft, after = change?.after ?? draft.sentAsNew
        guard PolicyQuestions.Risks(from: change?.before, to: after, idsOfAll: idsOfAll).asks else { return await send(draft, change, with: repository) }
        let facts = await facts(now, change?.before, after)
        question = PolicyQuestions.save(now, change?.before, after, shown: shown(after), idsOfAll: idsOfAll, facts) { [weak self] in
            // It holds the question itself.
            guard let self else { return }
            await run { await self.send(draft, change, with: $0) }
        }
    }

    /// A change that the server did not confirm is there by now. The form goes on from it, so its old values can be saved again.
    private func follow(_ now: Policy) -> Bool {
        guard let sent, let new = PolicyDraft(now), new.isSame(as: sent.change.after) else { return false }
        // Somebody else can have changed these two meanwhile, and that is no change of this form.
        if sent.draft.name == start.name, name == start.name { name = new.name }
        if sent.draft.description == start.description, description == start.description { description = new.description }
        (original, start, saved) = (now, new, .nothing)
        (chosenSSHPorts, self.sent) = (nil, nil)
        return true
    }

    private var idsOfAll: Set<NetBirdGroup.ID> { Set(groupNames.keys.filter { groupName($0) == NetBirdGroup.nameOfAll }) }
    private func shown(_ draft: PolicyDraft) -> Policy { draft.shown(id: original?.id ?? "", groupName: groupName) }

    private func facts(_ now: Policy?, _ before: PolicyDraft?, _ after: PolicyDraft) async -> PolicyQuestions.Facts {
        let hasGroups = await groups.load(), hasPeers = await peers.load()
        if after.postureCheckIDs != before?.postureCheckIDs { await policies.loadChecks() }
        learnNames()
        let isCurrent = hasGroups && hasPeers, names = self.names
        // Whoever is cut off is on a side now. A policy that blocks can also cut off who comes to it.
        let sides = PolicyQuestions.Risks(from: before, to: after, idsOfAll: idsOfAll).changesBlock ? [now, shown(after)] : [now]
        let devices = sides.compactMap { $0?.rules }.map { names.ownDevice(in: $0, list: peers.list, isCurrent: isCurrent, ownAddresses: ownAddresses()) }
        let device: PolicyNames.OwnDevice = devices.contains(.isIn) ? .isIn : devices.contains(.unknown) ? .unknown : .isNotIn
        let lines = now.map { PolicyText.changes(from: $0, to: shown(after), names, checks: policies.checks) }
        return PolicyQuestions.Facts(names: names, ownDevice: device, isCurrent: isCurrent, isPolicyCurrent: true, changes: lines)
    }

    /// `change` is from the latest look at the policy, nil for a new one.
    private func send(_ draft: PolicyDraft, _ change: PolicyChange?, with repository: PolicyRepository) async {
        isSending = true
        guard let original, let change else { return await create(draft, with: repository) }
        do throws(PolicyWriteError) {
            switch try await repository.save(original, draft: draft, overwriting: []) {
            case .saved(let policy):
                // Even if the list cannot be loaded now.
                policies.add(policy)
                await policies.load()
                result = .saved(policy.id)
            case .conflict:
                // It changed since the look right before.
                guard let now = await look(with: repository), let change = PolicyChange(draft, from: original, onto: now), await showConflicts(change, now) else { return problem = .changedAgain }
            case .outcomeUnknown(let current):
                if let current { policies.add(current) }
                settle(current, draft, change, nil)
            // The server can fail after it saved.
            case .refused(let error): settle(await look(with: repository), draft, change, error)
            }
        } catch {
            await explain(error, with: repository)
        }
    }

    private func look(with repository: PolicyRepository) async -> Policy? {
        guard let policy = try? await repository.policy(id: original?.id ?? "") else { return nil }
        policies.add(policy)
        return policy
    }

    /// `current` is what the server had after the change was sent, nil if nobody knows.
    private func settle(_ current: Policy?, _ draft: PolicyDraft, _ change: PolicyChange, _ error: APIError?) {
        problem = error.map(Problem.api)
        let isRefused = if case .rejected? = error { true } else { false }
        if !isRefused { sent = (draft, change) }
        guard let current, let original else { return saved = .unknown }
        let now = PolicyDraft(current)
        // `original` can be older than what the server had, but the latest look is never older than it.
        if let now, now.isSame(as: change.after) { return result = .saved(original.id) }
        // After a clear no the rest is from somebody else, and the reason and the form stay.
        if isRefused { return saved = .nothing }
        if let now, now.isSame(as: change.before) { return saved = error == nil ? .notThere : .nothing }
        result = .differs(.different(shown(change.after), current, names, checks: policies.checks))
    }

    /// Nothing was sent.
    private func explain(_ error: PolicyWriteError, with repository: PolicyRepository) async {
        switch error {
        case .api(let error): problem = .api(error)
        case .problems: problem = .unchecked
        case .notRepresentable: problem = .notSafe(await look(with: repository)?.limit)
        case .missing(.groups(let ids)):
            await groups.load()
            problem = groups.problem == .forbidden || !hasGroupList ? .unlistedGroups : .missingGroups(ids.map(groupName))
        case .missing(.postureChecks(let ids)):
            await policies.loadChecks()
            problem = policies.checksProblem == .forbidden || !canChooseChecks ? .unlistedChecks : .missingChecks(ids.map { checkNames[$0] ?? $0 })
        }
    }

    // MARK: A new policy

    private func create(_ draft: PolicyDraft, with repository: PolicyRepository) async {
        triedNames.insert(draft.name)
        let before: ModelList<Policy>
        do throws(APIError) {
            // Somebody else can have made one while the form was open.
            before = try await repository.policies()
        } catch {
            if policies.lost.mayHave(triedNames, in: nil) { saved = .unknown } else { problem = .api(error) }
            return
        }
        // A second one is only made if the attempts before came to nothing, also those of an earlier form.
        policies.lost.settle(before, quietFor: triedNames)
        guard !isSettled(by: before) else { return }
        saved = .nothing
        do throws(PolicyWriteError) {
            guard let policy = try await policies.create(draft, before: before, with: repository) else {
                saved = .unknown
                guard await policies.load(quietFor: triedNames), let list = policies.list, !isSettled(by: list) else { return }
                return saved = before.items.contains { $0.name == draft.name } ? .taken : .notThere
            }
            await policies.load()
            result = .saved(policy.id)
        } catch {
            await explain(error, with: repository)
        }
    }

    /// Whether the list leaves nothing to send: it has the policy now, or an entry that may be it.
    private func isSettled(by list: ModelList<Policy>) -> Bool {
        let found = list.items.filter { policies.lost.ids.contains($0.id) && !lostBefore.contains($0.id) && $0.name.map(triedNames.contains) == true }
        if !found.isEmpty {
            found.forEach(policies.add)
            result = .found(found)
            return true
        }
        guard policies.lost.mayHave(triedNames, in: list) else { return false }
        saved = .unknown
        return true
    }

    // MARK: Somebody else

    /// False if there are none.
    private func showConflicts(_ change: PolicyChange, _ now: Policy) async -> Bool {
        guard !change.conflicts.isEmpty else { return false }
        // The other person can have chosen what is not in the lists yet.
        await groups.load()
        await peers.load()
        await policies.loadChecks()
        learnNames(now)
        learnNames()
        different = (now, change)
        keepsOwn = [:]
        conflicts = conflicts(change)
        return true
    }

    private static let traffic: Set = ["protocol", "ports", "authorized_groups"]
    /// As in the form.
    private static let order = ["action", "protocol", "sources", "destinations", "bidirectional", "ports", "authorized_groups", "source_posture_checks", "name", "description", "enabled"]

    private func conflicts(_ change: PolicyChange) -> [Conflict] {
        var fields = Set(change.conflicts.map(\.field))
        let names = self.names, sides = [change.after, change.before].map(shown)
        func conflict(_ id: String, _ fields: Set<String>, _ title: LocalizedStringResource, _ text: (Policy) -> LocalizedStringResource) -> Conflict {
            Conflict(id: id, fields: fields, title: title, mine: text(sides[0]), theirs: text(sides[1]))
        }
        var conflicts: [Conflict] = []
        // Ports and SSH users belong to their protocol. Their protocol with my ports, which can be none, could open all of them.
        if change.before.protocolName != change.after.protocolName, !fields.isDisjoint(with: Self.traffic) {
            fields.subtract(Self.traffic)
            conflicts.append(conflict("protocol", Self.traffic, PolicyText.protocolLabel) { PolicyText.trafficWithUsers($0, names) })
        }
        conflicts += fields.map { field in conflict(field, [field], PolicyText.title(ofField: field)) { PolicyText.value(ofField: field, $0, names, checks: policies.checks) } }
        return conflicts.sorted { (Self.order.firstIndex(of: $0.id) ?? .max) < (Self.order.firstIndex(of: $1.id) ?? .max) }
    }

    /// Takes over the chosen sides. Afterwards the form is about the policy as the server had it in the conflict, so a third
    /// change is a conflict again and not overwritten.
    private func resolve() {
        guard let (now, change) = different else { return }
        let theirs = conflicts.filter { keepsOwn[$0.id] == false }.reduce(into: Set<String>()) { $0.formUnion($1.fields) }
        (original, start) = (now, change.before)
        (conflicts, keepsOwn, different) = ([], [:], nil)
        let chosen = change.taking(theirs)
        fill(chosen)
        chosenSSHPorts = isSSH && start.protocolName == protocolName ? chosen.ports : nil
    }

    // MARK: What is left to say

    static let mayExist = LocalizedStringResource("The policy may have been created", comment: "Title of a notice. The server did not confirm a new policy.")
    static let look = LocalizedStringResource("Open it and check what it allows.", comment: "Below 'The policy may have been created'. 'It' is a policy that may be the new one.")

    /// Below `mayExist`, on the page in place of the form. With more than one, the page shows them below.
    func foundSentences(_ found: [Policy]) -> [LocalizedStringResource] {
        guard found.count == 1, let policy = found.first else {
            return [LocalizedStringResource("The server did not confirm the new policy. These policies are new in the list, and one of them may be it.", comment: "Below 'The policy may have been created'. The policies follow below.")]
        }
        let changes = draft.map { PolicyText.changes(from: shown($0.sentAsNew), to: policy, names, checks: policies.checks) } ?? []
        return [LocalizedStringResource("The server did not confirm the new policy. “\(PolicyText.name(policy))” is in the list now and may be the one.", comment: "Below 'The policy may have been created'. The placeholder is the name of a policy.")]
            + (changes.isEmpty ? [] : [LocalizedStringResource("It is not as you entered it.", comment: "Below 'The policy may have been created'. 'It' is a policy that may be the new one. What is different follows."), PolicyText.different] + changes)
            + [Self.look]
    }

    var hasNotice: Bool { problem != nil || !conflicts.isEmpty || saved != .nothing }

    var noticeTitle: LocalizedStringResource {
        if !conflicts.isEmpty { return LocalizedStringResource("This policy is different on the server now", comment: "Title of a notice in the form for a policy. It changed since the form opened. Two values for each part follow.") }
        return switch (saved, isNew) {
        case (.nothing, true): LocalizedStringResource("The policy was not created", comment: "Error title above the form for a new policy. The reason follows.")
        case (.nothing, false): LocalizedStringResource("Nothing was saved", comment: "Error title above a form. The reason follows.")
        case (.unknown, true): Self.mayExist
        case (.unknown, false): LocalizedStringResource("The change may not have been saved completely.", comment: "Title of a notice after a change to a peer, a user, a group, a setup key or a policy.")
        case (.notThere, true): LocalizedStringResource("The policy is not in the list so far", comment: "Title of a notice in the form for a new policy. The server did not confirm it, and the list does not have it.")
        case (.notThere, false): LocalizedStringResource("The change is not on the server so far", comment: "Title of a notice in the form for a policy. The server did not confirm the change, and the policy is as before.")
        case (.taken, _): LocalizedStringResource("There is no new policy with this name yet", comment: "Title of a notice in the form for a new policy. The server did not confirm it, and an older one in the list has the name.")
        }
    }

    var noticeSentences: [LocalizedStringResource] {
        guard conflicts.isEmpty else {
            return [LocalizedStringResource("It changed after you opened the form, so Carnelian sent nothing this time.", comment: "Below 'This policy is different on the server now'."), ConflictSection.advice]
        }
        return (problem.map(reason) ?? []) + savedSentences
    }

    private var savedSentences: [LocalizedStringResource] {
        switch (saved, isNew) {
        case (.nothing, _): []
        case (.unknown, true): [LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. If you save again, Carnelian checks the list first.", comment: "Notice in the form for a new user, a new setup key or a new policy.")]
        case (.unknown, false): [LocalizedStringResource("Carnelian could not find out what the server has now. If you save again, Carnelian looks at the policy first.", comment: "Notice in the form for a policy, after a change that the server did not confirm.")]
        case (.notThere, true): [LocalizedStringResource("The server did not confirm it. A slow server can still create it, so Carnelian checks the list first if you save again.", comment: "Notice in the form for a new setup key or a new policy that is not in the list so far.")]
        case (.notThere, false): [LocalizedStringResource("The server did not confirm it, and the policy is still as it was. A slow server can still make the change, so Carnelian looks at the policy first if you save again.", comment: "Below 'The change is not on the server so far', in the form for a policy.")]
        case (.taken, _): [LocalizedStringResource("The server did not confirm it. The policy with this name was in the list before you tried. A slow server can still create the new one, so Carnelian checks the list first if you save again.", comment: "Below 'There is no new policy with this name yet'.")]
        }
    }

    private func reason(_ problem: Problem) -> [LocalizedStringResource] {
        func names(_ names: [String]) -> String { names.sorted { $0.isListed(before: $1) ?? false }.map(\.withBreakPoints).joined(separator: ", ") }
        return switch problem {
        case .api(.unexpectedResponse), .unchecked:
            isNew
                ? [LocalizedStringResource("Carnelian could not check the lists of the server, so it sent nothing. Try again.", comment: "Below 'The policy was not created'.")]
                : [LocalizedStringResource("Carnelian could not check the policy, so it changed nothing. Try again.", comment: "Notice below “… was not switched on”.")]
        case .api(let error) where ErrorText(error).quote != nil: [LocalizedStringResource("The server gave this reason:", comment: "Below a title such as 'The group was not deleted'. The server's own words follow.")]
        case .api(let error): [ErrorText(error).advice]
        case .missingGroups(let missing): [LocalizedStringResource("Carnelian does not find these groups on the server: \(names(missing)). Someone may have deleted them, or they are so new that they are not in the list yet. Look at the choice before you save again.", comment: "Reason why a policy was not saved. The placeholder is one or more names of groups.")]
        case .missingChecks(let missing): [LocalizedStringResource("Carnelian does not find these posture checks on the server: \(names(missing)). Someone may have deleted them. Look at the choice before you save again.", comment: "Reason why a policy was not saved. The placeholder is one or more names of posture checks.")]
        case .unlistedGroups: [LocalizedStringResource("Carnelian cannot read the groups now, so it can only save those that the policy has already.", comment: "Reason why a policy was not saved.")]
        case .unlistedChecks: [LocalizedStringResource("Carnelian cannot read the posture checks now, so it can only save those that the policy has already.", comment: "Reason why a policy was not saved.")]
        case .gone: [LocalizedStringResource("Carnelian does not find it on the server any more. Someone may have deleted it.", comment: "Notice below “… was not switched on”. 'It' is a policy.")]
        case .notSafe(let limit): [LocalizedStringResource("Someone else changed the policy, and Carnelian cannot change it safely now.", comment: "Reason why a policy was not saved.")] + (limit.map { [PolicyText.reason($0)] } ?? [])
        case .changedAgain: [LocalizedStringResource("Someone else changed the policy in this moment, so Carnelian sent nothing. Save again to see what is different.", comment: "Reason why a policy was not saved.")]
        case .choices: [LocalizedStringResource("The values you chose do not go together yet. Look at the marked parts of the form.", comment: "Reason why a policy was not saved, after the user picked one of two values for some parts.")]
        }
    }

    var quote: String? { if case .api(let error)? = problem { ErrorText(error).quote } else { nil } }

    /// For the page behind the form once it is closed. Nil if there is nothing to say. The list speaks for a new policy.
    var closingReport: PolicySaveReport? {
        if case .differs(let report)? = ending { return report }
        guard ending == nil, let original, saved != .nothing else { return nil }
        return PolicySaveReport(
            title: LocalizedStringResource("Result unknown for “\(PolicyText.name(original))”", comment: "Title of a notice. A policy was changed, switched or deleted, but no answer came back. The placeholder is its name."),
            sentences: [LocalizedStringResource("The server did not confirm your change, so it may have worked or not. Pull down to load the policy again.", comment: "Notice on the page of a policy, after the form for it was closed.")]
        )
    }
}

private extension PolicyEditModel.Side {
    init(_ side: PolicyDraft.Side, other: Resource?) {
        self.other = other
        switch side {
        case .groups(let ids): groupIDs = ids
        case .resource(let id, "peer"): (kind, peerID) = (.peer, id)
        case .resource(let id, let type): (kind, self.other) = (.other, Resource(id: id, type: type))
        }
    }

    var chosen: PolicyDraft.Side {
        switch kind {
        case .groups: .groups(groupIDs)
        // Without an ID it counts as empty.
        case .peer: .resource(id: peerID ?? "", type: "peer")
        case .other: .resource(id: other?.id ?? "", type: other?.type ?? "")
        }
    }
}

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

    static func offersEditing(_ policy: Policy, _ session: ServerSession) -> Bool { policy.limit == nil && PolicyRights(session).changes }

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
        guard !isPreparing, self.form == nil else { return }
        isPreparing = true
        defer { isPreparing = false }
        guard await prepare() else { return }
        await groups.load()
        await peers.load()
        await policies.loadChecks()
        guard !session.reads.isOver, self.form == nil else { return }
        self.form = form()
    }

    private func model(_ policy: Policy?, _ session: ServerSession) -> PolicyEditModel? {
        // The page can go, and the form with it, without a lock.
        PolicyEditModel(policy, policies: policies, groups: groups, peers: peers, session: session, isShown: { [reads = session.reads, weak self] in !reads.isOver && self?.form != nil }, ownAddresses: ownAddresses)
    }
}
