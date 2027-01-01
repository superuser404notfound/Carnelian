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
    /// Made with the first look at the list, and kept: it may have something to say about a token that did not arrive.
    @State private var tokens: TokensModel?
    /// The same one, while its list is on screen.
    @State private var openedTokens: TokensModel?
    @State private var password: PasswordModel?
    /// The page after a new password leads there, and one sheet has to be gone before the next can come.
    @State private var opensTokensNext = false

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

    static let unnamedGroups = LocalizedStringResource("Carnelian does not find every group in the list and shows an ID for it.", comment: "Note below the auto-assigned groups of a user or a setup key, and in the form for a user below those that the server does not accept.")
    static let unreadGroups = LocalizedStringResource("Carnelian could not read the groups, so it shows IDs in place of their names.", comment: "Note below the auto-assigned groups of a user or a setup key.")
    static let hiddenGroups = LocalizedStringResource("Your NetBird user is not allowed to see the groups, so Carnelian shows IDs in place of their names.", comment: "Note below the auto-assigned groups of a user or a setup key, if the role of the user of the app gives no access to groups. 'Their' are the groups.")

    static let isNotFound = LocalizedStringResource("Carnelian does not find this user", comment: "In place of a user's page, when the server sent entries that the app could not read.")
    static let isGone = LocalizedStringResource("This user is gone", comment: "In place of a user's page. They are not on the server any more.")
    static let isHidden = LocalizedStringResource("Someone deleted this user, or your own NetBird user is not allowed to see this user any more.", comment: "Sentence in place of the page of a user, below 'This user is gone'. Both are possible, the app does not know which. 'Your own NetBird user' is the one the app signs in as.")
    static let isUnreadable = LocalizedStringResource("Someone deleted this user, or the server sent the user in a way that Carnelian cannot read.", comment: "Sentence in place of the page of a user, below 'Carnelian does not find this user'. Both are possible, the app does not know which.")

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
            UserEditView(model: form) { model.finishEditing() }
        }
        .sheet(item: $openedTokens, onDismiss: tokensClosed) { tokens in
            TokensView(model: tokens, session: session) { openedTokens = nil }
        }
        .sheet(item: $password, onDismiss: openTokensNext) { form in
            PasswordView(model: form, openTokens: readsTokens ? { (opensTokensNext, password) = (true, nil) } : nil) { password = nil }
        }
        // Not before the question is off the screen, it would be left without its page.
        .onChange(of: model.isDeleted && warning == nil) { if model.isDeleted, warning == nil { close() } }
        .showsReport(model.noticeCount, at: $position) { model.report.map { [$0.title] + $0.sentences } ?? [] }
        .onChange(of: model.noticeCount) {
            if let failure = model.failure { announce([failure.title, failure.reason]) }
        }
        .task { await model.refresh() }
    }

    private func page(_ user: User) -> some View {
        Page(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name: user.displayName)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                UserStatusLabel(user: user)
            }
            if let report = model.report { ReportNotice(title: report.title, sentences: report.sentences) }
            // Also without the list of tokens, which may have gone together with this page.
            UnseenNotices(unseen: session.reads.unseen.filter { $0.tokenOwner == user.id }, session: session)
            if isAlone, let problem = users.problem { NotLoaded(UsersView.notLoaded, problem: problem) }
            // Nothing else can be done with them, so it stands where one looks first.
            if user.state == .pending { actions([.approve, .reject]) }
            if user.state != .pending, session.allows(.update, .users), !user.isEditable {
                Notice {
                    Text("The server did not send everything about this user, so Carnelian cannot change this user safely. Use the NetBird dashboard.", comment: "Notice on the page of a user that can only be shown.")
                }
            }
            values(user)
            groups
            if user.isServiceUser != true { peers }
            access
            if user.state != .pending { actions([.resend, .block, .unblock, .delete]) }
        }
        .scrollPosition($position)
        .refreshable { await model.refresh() }
        .toolbar {
            if model.offersEditing(session) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            await model.edit(session)
                            if model.editing == nil { sayTooLate(isOffered: model.offersEditing(session)) }
                        }
                    } label: {
                        Text("Edit", comment: "Button that opens the form for a peer, a user, a group, a policy or a setup key.")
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
            user.lastLogin.map { (LocalizedStringResource("Last login", comment: "Label of the time a peer or a user last signed in. The act of signing in is meant."), Text(verbatim: $0.formatted(date: .abbreviated, time: .shortened))) },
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
            note: model.groupsNote
        ) {
            Card {
                if let names = model.groupNames {
                    if names.isEmpty {
                        RowLabel { Text("None", comment: "Stands in place of a list that is empty: the auto-assigned groups of a user or a setup key, or the posture checks, sources or destinations of a policy. Also for a policy without a description. These can have different genders, so a neutral form is fine.") }
                    }
                    ForEach(names.indices, id: \.self) { index in
                        if index > 0 { RowSeparator() }
                        RowLabel { Text(name: names[index]) }
                    }
                } else {
                    RowLabel { Text("Carnelian could not read these groups.", comment: "In place of the auto-assigned groups of a user or a setup key.") }
                }
            }
        }
    }

    private var peers: some View {
        let peers = model.peers ?? [], notes = model.peerNotes
        return SettingsSection(title: Area.peers.title, note: peers.isEmpty || notes.isEmpty ? nil : LocalizedStringResource(paragraphs: notes)) {
            Card {
                if peers.isEmpty { RowLabel { Text(plain: LocalizedStringResource(paragraphs: notes)) } }
                LazyVStack(spacing: 0) {
                    ForEach(peers) { peer in
                        if peer.id != peers.first?.id { RowSeparator() }
                        Button { openPeer(peer.id) } label: {
                            NavigationRow(title: Text(name: peer.displayName), subtitle: peer.ip.map(Text.init(name:)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: Tokens and password

    private var readsTokens: Bool { model.user.map { UserRights($0, me: users.me, session: session).readsTokens } ?? false }

    @ViewBuilder private var access: some View {
        let hasPassword = model.offersPassword(session)
        if readsTokens || hasPassword {
            Card {
                if readsTokens {
                    Button(action: openTokens) { NavigationRow(title: Text(plain: TokensView.title)) }
                        .buttonStyle(.plain)
                }
                if readsTokens, hasPassword { RowSeparator() }
                if hasPassword {
                    ActionRow(PasswordView.title) { password = PasswordModel(userID: model.id, repository: users.repository, session: session) }
                }
            }
            .disabled(!model.opensOtherSheets)
        }
    }

    private func openTokens() {
        let list = tokens ?? TokensModel(userID: model.id, users: users, session: session)
        (tokens, openedTokens) = (list, list)
    }

    private func tokensClosed() { if let tokens, tokens.comesBack() { openedTokens = tokens } }

    private func openTokensNext() {
        guard opensTokensNext else { return }
        opensTokensNext = false
        openTokens()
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

    private func sayTooLate(isOffered: Bool) {
        if let text = model.tooLate(isOffered: isOffered) { announce([text]) }
    }

    private func button(_ action: UserAction) -> some View {
        Button {
            Task {
                if action == .approve || action == .resend { return await model.perform(action, session) }
                preparing = action
                warning = await model.warning(for: action, session)
                preparing = nil
                if warning == nil { sayTooLate(isOffered: model.offers(action, session)) }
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
