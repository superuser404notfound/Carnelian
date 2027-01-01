import NetBirdKit
import SwiftUI

struct PolicyView: View {
    let id: Policy.ID
    let policies: PolicyStore
    /// Not kept in the model: read-only mode can change while the page is open.
    let session: ServerSession
    /// The list next to this page shows it already.
    let isAlone: Bool
    let openGroup: (NetBirdGroup.ID) -> Void
    let openPeer: (Peer.ID) -> Void
    /// The policy was deleted here.
    let close: () -> Void
    @State private var model: PolicyModel
    @State private var sheet: PolicyFormSheet
    @State private var position = ScrollPosition()
    /// The way back led here again, after the policy was deleted on another page.
    @State private var isBack = false

    static let isGone = LocalizedStringResource("This policy is gone", comment: "In place of a policy's page. It is not on the server any more.")
    static let isHidden = LocalizedStringResource("Someone deleted this policy, or your NetBird user is not allowed to see it any more.", comment: "Sentence in place of the page of a policy, below 'This policy is gone'. Both are possible, the app does not know which.")
    static let isUnreadable = LocalizedStringResource("Someone deleted this policy, or the server sent it in a way that Carnelian cannot read.", comment: "Sentence in place of the page of a policy, below 'Carnelian does not find this policy'. Both are possible, the app does not know which.")
    static let noRules = LocalizedStringResource("Carnelian could not read the rules.", comment: "In place of what a policy is for, in the list and on its page.")

    init(
        id: Policy.ID, policies: PolicyStore, groups: GroupStore, peers: PeerStore, session: ServerSession, isAlone: Bool,
        openGroup: @escaping (NetBirdGroup.ID) -> Void, openPeer: @escaping (Peer.ID) -> Void, close: @escaping () -> Void
    ) {
        self.id = id
        self.policies = policies
        self.session = session
        self.isAlone = isAlone
        self.openGroup = openGroup
        self.openPeer = openPeer
        self.close = close
        let model = PolicyModel(policies: policies, groups: groups, peers: peers, session: session), sheet = PolicyFormSheet(policies: policies, groups: groups, peers: peers)
        sheet.takeTurns(with: model)
        _model = State(initialValue: model)
        _sheet = State(initialValue: sheet)
    }

    /// Who may change policies reads it in the reason why the app cannot change this one.
    static func saysLaterRules(_ policy: Policy, _ session: ServerSession) -> Bool { (policy.rules?.count ?? 0) > 1 && !PolicyRights(session).changes }

    static func goneText(_ id: Policy.ID, _ policies: PolicyStore) -> LocalizedStringResource {
        policies.confirmedDeletions.contains(id)
            ? LocalizedStringResource("You have deleted it.", comment: "Sentence in place of the page of a policy, below 'This policy is gone'. 'It' is the policy.")
            : LocalizedStringResource("It is no longer on the server.", comment: "Sentence in place of the page of a policy, below 'This policy is gone'. 'It' is the policy. The app does not know who deleted it.")
    }

    private var isDeleted: Bool { model.deletedIDs.contains(id) }

    var body: some View {
        // The question hangs on something that stays when the policy goes.
        ZStack {
            if let policy = model.policy(id) {
                page(policy, model.names)
            } else if policies.list == nil {
                // Reached from a group, there is no list that would say it.
                if let problem = policies.problem, !policies.isLoading { ErrorView(error: problem) { Task { await model.refresh() } } } else { ProgressView() }
            } else if !isDeleted, policies.list?.skipped != 0 {
                // It may be one of the entries that could not be read.
                MessageView(
                    symbol: "questionmark.circle",
                    title: LocalizedStringResource("Carnelian does not find this policy", comment: "In place of a policy's page, when the server sent entries that the app could not read."),
                    text: Self.isUnreadable
                )
            } else if isDeleted {
                if isBack {
                    MessageView(
                        symbol: "questionmark.circle", title: Self.isGone,
                        text: Self.goneText(id, policies)
                    )
                }
            } else {
                MessageView(
                    symbol: "questionmark.circle",
                    title: Self.isGone,
                    text: Self.isHidden
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .confirmChange(item: $model.question)
        .sheet(item: $sheet.form) { form in
            PolicyEditView(model: form) { _ in sheet.form = nil }
        }
        // Not before the question is off the screen, it would be left without its page.
        .onChange(of: isDeleted && model.question == nil) { if isDeleted, model.question == nil { close() } }
        .showsReport(model.noticeCount, at: $position) { model.notice.map { [$0.title] + $0.sentences } ?? [] }
        .showsReport(sheet.noticeCount, at: $position) { sheet.report.map { [$0.title] + $0.sentences } ?? [] }
        .onAppear {
            model.appeared()
            isBack = isDeleted
        }
        .onDisappear(perform: model.disappeared)
        .task { await model.refresh() }
    }

    private func page(_ policy: Policy, _ names: PolicyNames) -> some View {
        Page(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name: policy.displayName)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                PolicyStatusLabel(isOn: policy.isOn)
                if let description = policy.description, !description.isEmpty { Text(name: description) }
            }
            if let notice = model.notice { PolicyNoticeView(notice: notice) }
            if let report = sheet.report { ReportNotice(title: report.title, sentences: report.sentences) }
            if isAlone, let problem = policies.problem { NotLoaded(PoliciesView.notLoaded, problem: problem) }
            if PolicyRights(session).changes, let limit = policy.limit { limitNotice(limit) }
            let rules = policy.rules ?? []
            if Self.saysLaterRules(policy, session) { Text(plain: PolicyQuestions.laterRules) }
            if rules.isEmpty { Card { RowLabel { Text(plain: Self.noRules) } } }
            ForEach(rules.indices, id: \.self) { index in
                if rules.count > 1 {
                    Text("Rule \(index + 1) of \(rules.count)", comment: "Heading on the page of a policy with several rules, for example 'Rule 1 of 2'.")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }
                rule(rules[index], of: policy, names, isOneOfSeveral: rules.count > 1)
            }
            checks(policy)
            actions(policy)
        }
        .scrollPosition($position)
        .refreshable { await model.refresh() }
        .toolbar {
            if PolicyFormSheet.offersEditing(policy, session) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            await sheet.edit(id, session)
                            // The button is gone then, and VoiceOver would say nothing.
                            if sheet.form == nil, let now = model.policy(id), now.limit != nil { announce([Self.cannotChange]) }
                        }
                    } label: {
                        Text("Edit", comment: "Button that opens the form for a peer, a user, a group, a policy or a setup key.")
                    }
                    .disabled(sheet.isPreparing || model.isWorking)
                }
            }
        }
    }

    private static let cannotChange = LocalizedStringResource("Carnelian cannot change this policy", comment: "Title of a notice on the page of a policy. The reason follows.")

    private func limitNotice(_ limit: PolicyLimit) -> some View {
        Notice {
            Text(plain: Self.cannotChange)
                .font(.headline)
            Text(plain: PolicyText.reason(limit))
            if PolicyRights(session).deletes {
                Text("You can only delete it here.", comment: "Sentence on the page of a policy, after the reason why the app cannot change it. 'It' is the policy.")
            }
        }
    }

    // MARK: Rules

    @ViewBuilder private func rule(_ rule: Policy.Rule, of policy: Policy, _ names: PolicyNames, isOneOfSeveral: Bool) -> some View {
        let rows: [(title: LocalizedStringResource, value: LocalizedStringResource)?] = [
            isOneOfSeveral ? (PolicyText.stateTitle, rule.isEnabled?.title ?? SetupKey.unknown) : nil,
            (PolicyText.effectTitle, PolicyText.effect(rule.action)),
            (PolicyText.protocolLabel, PolicyText.protocolTitle(rule.protocolName)),
            PolicyText.showsPorts(rule) ? (PolicyText.portsTitle, PolicyText.ports(PolicyText.portTexts(rule))) : nil,
            (PolicyText.directionTitle, PolicyText.direction(rule.isBidirectional)),
        ]
        let shown = rows.compactMap(\.self)
        Card {
            ForEach(shown.indices, id: \.self) { index in
                if index > 0 { RowSeparator() }
                ValueRow(title: shown[index].title, value: Text(plain: shown[index].value))
            }
        }
        ForEach(PolicyNames.End.allCases, id: \.self) { side(names.side([rule], $0), $0) }
        if let access = PolicyText.sshAccess(rule, names) { ssh(access, rule, policy) }
    }

    private func side(_ side: PolicySide, _ end: PolicyNames.End) -> some View {
        SettingsSection(title: PolicyText.sideTitle(end)) {
            Card {
                if !side.isReadable {
                    RowLabel { Text("Carnelian could not read all of this side.", comment: "On the page of a policy, in place of its sources or destinations or above some of them.") }
                } else if side.members.isEmpty {
                    RowLabel { Text(plain: PolicyText.nobody(end)) }
                }
                ForEach(side.members) { member in
                    if member != side.members.first || !side.isReadable { RowSeparator() }
                    let kind = PolicyText.kind(member.kind).map { Text(plain: $0) }
                    if member.isListed {
                        Button { if member.kind == .group { openGroup(member.id) } else { openPeer(member.id) } } label: { NavigationRow(title: Text(name: member.name), subtitle: kind) }
                            .buttonStyle(.plain)
                    } else {
                        RowLabel {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name: member.name)
                                kind?.font(.subheadline).foregroundStyle(Theme.secondaryInk)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func ssh(_ access: PolicyText.SSHAccess, _ rule: Policy.Rule, _ policy: Policy) -> some View {
        SettingsSection(
            title: PolicyText.sshTitle,
            note: PolicyText.note(access, rule, of: policy)
        ) {
            Card {
                if case .limited(let entries) = access {
                    ForEach(entries.indices, id: \.self) { index in
                        if index > 0 { RowSeparator() }
                        ValueRow(title: nil, value: Text(plain: PolicyText.users(entries[index].users)), name: entries[index].group)
                    }
                } else {
                    RowLabel { Text(plain: PolicyText.ssh(access)) }
                }
            }
        }
    }

    // MARK: Posture checks

    @ViewBuilder private func checks(_ policy: Policy) -> some View {
        let checks = PolicyText.checks(policy, policies.checks)
        SettingsSection(
            title: PolicyText.checksTitle,
            note: checks?.isEmpty == false ? LocalizedStringResource("The policy counts only for sources that pass all of these.", comment: "Note below the posture checks on the page of a policy. 'These' are the posture checks. 'Counts' means: applies.") : nil
        ) {
            Card {
                if let checks {
                    if checks.isEmpty { RowLabel { Text(plain: PolicyText.none) } }
                    ForEach(checks.indices, id: \.self) { index in
                        if index > 0 { RowSeparator() }
                        RowLabel { Text(name: checks[index]) }
                    }
                } else {
                    RowLabel { Text("Carnelian could not read the posture checks.", comment: "On the page of a policy, in place of its posture checks. 'Posture check' is a NetBird term.") }
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private func actions(_ policy: Policy) -> some View {
        let act = model.offeredSwitch(policy, session), deletes = model.offersDeleting(session)
        if act != nil || deletes {
            Card {
                if let act { ActionRow(PolicyQuestions.actionTitle(act)) { Task { await model.switchPolicy(id, act, session) } } }
                if act != nil, deletes { RowSeparator() }
                if deletes { ActionRow(PolicyQuestions.actionTitle(.delete)) { Task { await model.askToDelete(id, session) } } }
            }
            .disabled(model.isWorking || sheet.isPreparing)
        }
    }
}
