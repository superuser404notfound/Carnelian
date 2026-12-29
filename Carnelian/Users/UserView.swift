import NetBirdKit
import SwiftUI

struct UserView: View {
    let users: UserStore
    /// Not kept in the model: read-only mode can change while the page is open.
    let session: ServerSession
    /// The list next to this page shows it already.
    let isAlone: Bool
    let openPeer: (Peer.ID) -> Void
    /// The user was deleted here.
    let close: () -> Void
    @State private var model: UserDetailModel
    @State private var warning: ChangeWarning?
    /// The action whose question is on its way.
    @State private var preparing: UserAction?
    @State private var position = ScrollPosition()

    init(
        id: User.ID, users: UserStore, peers: PeerStore, groups: GroupStore, session: ServerSession, isAlone: Bool,
        openPeer: @escaping (Peer.ID) -> Void, close: @escaping () -> Void
    ) {
        self.users = users
        self.session = session
        self.isAlone = isAlone
        self.openPeer = openPeer
        self.close = close
        _model = State(initialValue: UserDetailModel(id: id, users: users, peers: peers, groups: groups, session: session))
    }

    static let roleTitle = LocalizedStringResource("Role", comment: "Label of a user's role, and the filter for it.")
    static let groupsTitle = LocalizedStringResource("Auto-assigned groups", comment: "Heading above the groups that the peers of a user join by themselves, as in the NetBird dashboard.")

    var body: some View {
        // The sheets hang on something that stays when the user goes.
        ZStack {
            if let user = model.user {
                page(user)
            } else if users.list == nil {
                ProgressView()
            } else if !model.isDeleted, users.list?.skipped != 0 {
                // They may be one of the entries that could not be read.
                MessageView(
                    symbol: "questionmark.circle",
                    title: LocalizedStringResource("Carnelian does not find this user", comment: "In place of a user's page, when the server sent entries that the app could not read."),
                    text: LocalizedStringResource("Someone deleted them, or the server sent them in a way that Carnelian cannot read.", comment: "In place of the page of a user.")
                )
            } else if !model.isDeleted {
                MessageView(
                    symbol: "questionmark.circle",
                    title: LocalizedStringResource("This user is gone", comment: "In place of a user's page. They are not on the server any more."),
                    text: LocalizedStringResource("Someone deleted them, or your NetBird user may not see them any more.", comment: "In place of the page of a user.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .confirmChange(item: $warning)
        .sheet(item: $model.editing) { form in
            UserEditView(model: form) { model.finishEditing() }
        }
        // Not before the question is off the screen, it would be left without its page.
        .onChange(of: model.isDeleted && warning == nil) { if model.isDeleted, warning == nil { close() } }
        .showsReport(model.noticeCount, at: $position) { model.report.map { [$0.title] + $0.sentences } ?? [] }
        .onChange(of: model.noticeCount) {
            if let failure = model.failure { announce([failure.title, failure.reason]) }
        }
        .task { await model.refresh() }
    }

    private static let hasChanged = LocalizedStringResource("This user has changed meanwhile. The page shows how they are now.", comment: "Only spoken by VoiceOver, when a button is gone after a tap on it.")

    private func page(_ user: User) -> some View {
        Page(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name: user.displayName)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                UserStatusLabel(user: user)
            }
            if let report = model.report { ReportNotice(title: report.title, sentences: report.sentences) }
            if isAlone, let problem = users.problem { NotLoaded(UsersView.notLoaded, problem: problem) }
            // Nothing else can be done with them, so it stands where one looks first.
            if user.state == .pending { actions([.approve, .reject]) }
            if user.state != .pending, session.allows(.update, .users), !user.isEditable {
                Notice {
                    Text("The server did not send everything about this user, so Carnelian cannot change them safely. Use the NetBird dashboard.", comment: "Notice on the page of a user that can only be shown.")
                }
            }
            values(user)
            groups
            if user.isServiceUser != true { peers }
            if user.state != .pending { actions([.resend, .block, .unblock, .delete]) }
        }
        .scrollPosition($position)
        .refreshable { await model.refresh() }
        .toolbar {
            if UserRights(user, me: users.me, session: session).edits {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await model.edit() } } label: {
                        Text("Edit", comment: "Button that opens the form for a peer, a user or a group.")
                    }
                    .disabled(model.isPreparing || model.running != nil)
                }
            }
        }
    }

    // MARK: Values

    /// A row is missing if the server did not send its value.
    @ViewBuilder private func values(_ user: User) -> some View {
        let rows: [(title: LocalizedStringResource, value: Text)] = [
            user.email.flatMap { $0.isEmpty ? nil : (LocalizedStringResource("Email", comment: "Label of the email address of a user."), Text(name: $0)) },
            user.role.map { (Self.roleTitle, Text(plain: UserRole.title($0))) },
            user.lastLogin.map { (LocalizedStringResource("Last login", comment: "Label of the time a peer or a user last signed in."), Text(verbatim: $0.formatted(date: .abbreviated, time: .shortened))) },
        ].compactMap(\.self)
        if !rows.isEmpty {
            Card {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { RowSeparator() }
                    ValueRow(title: rows[index].title, value: rows[index].value)
                }
            }
        }
    }

    private var groups: some View {
        SettingsSection(
            title: Self.groupsTitle,
            note: model.hasUnnamedGroups ? LocalizedStringResource("Carnelian does not find every group in the list and shows an ID for it.", comment: "Note below the auto-assigned groups of a user.") : nil
        ) {
            Card {
                if let names = model.groupNames {
                    if names.isEmpty {
                        RowLabel { Text("None", comment: "In place of the groups of a user who has no auto-assigned ones.") }
                    }
                    ForEach(names.indices, id: \.self) { index in
                        if index > 0 { RowSeparator() }
                        RowLabel { Text(name: names[index]) }
                    }
                } else {
                    RowLabel { Text("Carnelian could not read these groups.", comment: "In place of the auto-assigned groups of a user.") }
                }
            }
        }
    }

    private var peers: some View {
        SettingsSection(title: Area.peers.title) {
            Card {
                if let peers = model.peers {
                    if peers.isEmpty {
                        RowLabel { Text("No peer belongs to this user.", comment: "On the page of a user and in the question before they are blocked or deleted.") }
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(peers) { peer in
                            if peer.id != peers.first?.id { RowSeparator() }
                            Button { openPeer(peer.id) } label: {
                                NavigationRow(title: Text(name: peer.displayName), subtitle: peer.ip.map(Text.init(name:)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    RowLabel { Text("Carnelian could not read the peers.", comment: "In place of the peers on the page of a user.") }
                }
            }
        }
    }

    // MARK: Actions

    /// With what went wrong right above, because the top can be off the screen when a button was tapped.
    @ViewBuilder private func actions(_ possible: [UserAction]) -> some View {
        if let failure = model.failure {
            Notice {
                Text(plain: failure.title)
                    .font(.headline)
                Text(plain: failure.reason)
                if let quote = failure.quote { Text(verbatim: quote) }
            }
        }
        let offered = possible.filter { model.offers($0, session) }
        if !offered.isEmpty {
            Card {
                ForEach(offered, id: \.self) { action in
                    if action != offered.first { RowSeparator() }
                    button(action)
                }
            }
        }
    }

    private func button(_ action: UserAction) -> some View {
        Button {
            Task {
                if action == .approve || action == .resend { return await model.perform(action) }
                preparing = action
                warning = await model.warning(for: action)
                preparing = nil
                // The button is gone then, and VoiceOver would say nothing.
                if warning == nil, model.user != nil, !model.offers(action, session) { announce([Self.hasChanged]) }
            }
        } label: {
            RowLabel {
                HStack(spacing: 10) {
                    if model.running == action || preparing == action { ProgressView() }
                    Text(plain: action.title)
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(model.isPreparing || model.running != nil)
    }
}
