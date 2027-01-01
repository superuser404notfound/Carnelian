import NetBirdKit
import SwiftUI

struct GroupView: View {
    let groups: GroupStore
    /// Not kept in the model: read-only mode can change while the page is open.
    let session: ServerSession
    /// The list next to this page shows it already.
    let isAlone: Bool
    let openPeer: (Peer.ID) -> Void
    let openPolicy: (Policy.ID) -> Void
    /// The group was deleted here.
    let close: () -> Void
    @State private var model: GroupDetailModel
    @State private var warning: ChangeWarning?
    @State private var position = ScrollPosition()

    init(
        id: NetBirdGroup.ID, groups: GroupStore, peers: PeerStore, session: ServerSession, isAlone: Bool,
        openPeer: @escaping (Peer.ID) -> Void, openPolicy: @escaping (Policy.ID) -> Void, close: @escaping () -> Void
    ) {
        self.groups = groups
        self.session = session
        self.isAlone = isAlone
        self.openPeer = openPeer
        self.openPolicy = openPolicy
        self.close = close
        _model = State(initialValue: GroupDetailModel(id: id, groups: groups, peers: peers, session: session))
    }

    var body: some View {
        // The sheets hang on something that stays when the group goes.
        ZStack {
            if let group = model.group {
                page(group, GroupRights(session))
            } else if groups.list == nil {
                ProgressView()
            } else if !model.isDeleted, groups.list?.skipped != 0 {
                // It may be one of the entries that could not be read.
                MessageView(
                    symbol: "questionmark.circle",
                    title: Self.isNotFound,
                    text: Self.isUnreadable
                )
            } else if !model.isDeleted {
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
        .confirmChange(item: $warning)
        .sheet(item: $model.editing) { form in
            GroupEditView(model: form) { model.finishEditing() }
        }
        // Not before the question is off the screen, it would be left without its page.
        .onChange(of: model.isDeleted && warning == nil) { if model.isDeleted, warning == nil { close() } }
        .showsReport(model.noticeCount, at: $position) {
            guard let report = model.report, !report.isEmpty else { return [] }
            return [report.title] + report.sentences
        }
        .onChange(of: model.noticeCount) {
            if let problem = model.deleteProblem { announce([Self.notDeleted, Self.reason(problem)]) }
        }
        .task { await model.refresh() }
    }

    static let isNotFound = LocalizedStringResource("Carnelian does not find this group", comment: "In place of a group's page, when the server sent entries that the app could not read.")
    static let isGone = LocalizedStringResource("This group is gone", comment: "In place of a group's page. It is not on the server any more.")
    static let isHidden = LocalizedStringResource("Someone deleted this group, or your NetBird user is not allowed to see it any more.", comment: "Sentence in place of the page of a group, below 'This group is gone'. Both are possible, the app does not know which.")
    static let isUnreadable = LocalizedStringResource("Someone deleted this group, or the server sent it in a way that Carnelian cannot read.", comment: "Sentence in place of the page of a group, below 'Carnelian does not find this group'. Both are possible, the app does not know which.")

    private static let notDeleted = LocalizedStringResource("The group was not deleted", comment: "Error title. The reason follows.")

    private static let isUsedNow = LocalizedStringResource("Something uses this group now, so you cannot delete it here.", comment: "Only spoken by VoiceOver, after a tap on 'Delete group'.")

    /// The advice for a refused form would not fit here.
    private static func reason(_ problem: APIError) -> LocalizedStringResource {
        let text = ErrorText(problem)
        return text.quote == nil ? text.advice : LocalizedStringResource("The server gave this reason:", comment: "Below a title such as 'The group was not deleted'. The server's own words follow.")
    }

    private func page(_ group: NetBirdGroup, _ rights: GroupRights) -> some View {
        Page(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name: group.displayName)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                GroupCounts(group: group)
                GroupOriginLabel(group: group)
            }
            notices
            if rights.changes, !group.isAll, !group.isEditable {
                Notice {
                    Text("The server did not send everything about this group, so Carnelian cannot change it safely. Use the NetBird dashboard.", comment: "Notice on the page of a group that can only be shown.")
                }
            }
            members(group)
            usage
            // Here and not at the top, which can be off the screen when the button was tapped.
            if let problem = model.deleteProblem {
                Notice {
                    Text(plain: Self.notDeleted)
                        .font(.headline)
                    Text(plain: Self.reason(problem))
                    if let quote = ErrorText(problem).quote { Text(verbatim: quote) }
                }
            }
            if model.offersDeletion(rights) { delete(rights) }
        }
        .scrollPosition($position)
        .refreshable { await model.refresh() }
        .toolbar {
            if model.offersEditing(rights) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            await model.edit(rights)
                            if model.editing == nil { sayTooLate(isOffered: model.offersEditing(rights)) }
                        }
                    } label: {
                        Text("Edit", comment: "Button that opens the form for a peer, a user, a group, a policy or a setup key.")
                    }
                    .disabled(model.isPreparing)
                }
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if let report = model.report, !report.isEmpty {
            ReportNotice(title: report.title, sentences: report.sentences)
        }
        if isAlone, let problem = groups.problem { NotLoaded(GroupsView.notLoaded, problem: problem) }
    }

    // MARK: Members

    private func members(_ group: NetBirdGroup) -> some View {
        SettingsSection(
            title: Area.peers.title,
            note: group.isAll ? LocalizedStringResource("Every peer is in the group All.", comment: "Note below the groups in the form for a peer, and below the peers on the page of the group All. 'All' is the name of a NetBird group, do not translate it.") : nil
        ) {
            Card {
                let members = model.members
                if group.allPeerIDs == nil {
                    RowLabel { Text("Carnelian could not read all peers of this group.", comment: "Above the peers on the page of a group.") }
                } else if members.isEmpty {
                    RowLabel { Text("No peer is in this group.", comment: "On the page of a group and in the question before it is deleted.") }
                }
                LazyVStack(spacing: 0) {
                    ForEach(members) { member in
                        if member.id != members.first?.id || group.allPeerIDs == nil { RowSeparator() }
                        if member.isListed {
                            Button { openPeer(member.id) } label: {
                                NavigationRow(title: Text(name: member.name), subtitle: member.address.map(Text.init(name:)))
                            }
                            .buttonStyle(.plain)
                        } else {
                            RowLabel { Text(name: member.name) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Usage

    private var usage: some View {
        SettingsSection(
            title: LocalizedStringResource("Used by", comment: "Heading above the policies, setup keys and users that use a group. What follows uses the group."),
            note: LocalizedStringResource("Carnelian does not look at routes, DNS, networks and invites here.", comment: "Note below the list of what uses a group. Those can use it too.")
        ) {
            Card {
                if let use = model.use {
                    let rows = rows(use)
                    ForEach(rows.indices, id: \.self) { index in
                        if index > 0 { RowSeparator() }
                        switch rows[index] {
                        case .policy(let policy):
                            Button { openPolicy(policy.id) } label: {
                                NavigationRow(title: Text(name: policy.displayName), subtitle: Text("Policy", comment: "Below the name of a policy that uses a group. NetBird term, do not translate."))
                            }
                            .buttonStyle(.plain)
                        case .names(let area, let names): Detail(area.titleInPage) { Text(name: names.joined(separator: ", ")) }
                        case .text(let text): RowLabel { Text(plain: text) }
                        }
                    }
                } else {
                    RowLabel {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private enum UseRow {
        case policy(Policy)
        case names(Area, [String])
        case text(LocalizedStringResource)
    }

    private func rows(_ use: GroupUse) -> [UseRow] {
        var rows = use.policies.map(UseRow.policy) + [(Area.setupKeys, use.usage.setupKeyNames), (.users, use.usage.userNames)]
            .filter { !$0.1.isEmpty }
            .map { UseRow.names($0, $1.sorted { $0.isListed(before: $1) ?? false }) }
        if use.isComplete, !use.isUsed {
            rows.append(.text(LocalizedStringResource("No policy, setup key or user uses this group.", comment: "On the page of a group, below 'Used by'.")))
        } else if !use.isUsed, use.unread.count < 3 {
            rows.append(.text(LocalizedStringResource("Nothing that Carnelian could read uses this group.", comment: "On the page of a group, below 'Used by'. A note about what could not be read follows.")))
        }
        if !use.unread.isEmpty {
            let areas = use.unread.map { String(localized: $0.titleInPage) }.joined(separator: ", ")
            rows.append(.text(LocalizedStringResource("Carnelian could not read everything. These may use this group too: \(areas).", comment: "On the page of a group, below 'Used by'. The placeholder is one or more of Policies, Setup Keys and Users.")))
        }
        if use.unreadEntries > 0 {
            rows.append(.text(LocalizedStringResource("Carnelian could not fully read \(use.unreadEntries) entries, so they may use this group.", comment: "On the page of a group, below 'Used by'. The placeholder is a number of policies, setup keys and users.")))
        }
        return rows
    }

    // MARK: Deleting

    private func sayTooLate(isOffered: Bool) {
        if let text = model.tooLate(isOffered: isOffered) { announce([text]) }
    }

    private func delete(_ rights: GroupRights) -> some View {
        Button {
            Task {
                warning = await model.deleteWarning()
                // The button is gone then, and VoiceOver would say nothing.
                guard warning == nil else { return }
                if model.group != nil, model.use?.isUsed == true { announce([Self.isUsedNow]) } else { sayTooLate(isOffered: model.offersDeletion(rights)) }
            }
        } label: {
            RowLabel {
                HStack(spacing: 10) {
                    if model.isPreparing { ProgressView() }
                    Text("Delete group", comment: "Button that deletes a group. 'Group' is an ordinary word here, translate it.")
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(model.isPreparing)
        .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
    }
}
