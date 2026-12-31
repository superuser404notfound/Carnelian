import NetBirdKit
import SwiftUI

struct UsersView: View {
    let users: UserStore
    @Binding var filter: UserFilter
    let selected: User.ID?
    /// On the iPhone the list already exists behind the menu, and stays behind an open user.
    var isCovered = false
    /// Not kept in the model: read-only mode can change while the list is open.
    let session: ServerSession
    let open: (User.ID) -> Void
    @State private var sheets: UserSheets
    @State private var position = ScrollPosition()
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Like the list on an upright iPad. Every iPhone is wider.
    @State private var isNarrow = false

    static let notLoaded = LocalizedStringResource("Users not loaded", comment: "Title of a notice. The reason follows. 'Users' is a NetBird term.")

    init(
        users: UserStore, groups: GroupStore, session: ServerSession, filter: Binding<UserFilter>, selected: User.ID?, isCovered: Bool = false,
        open: @escaping (User.ID) -> Void
    ) {
        self.users = users
        self.session = session
        _filter = filter
        self.selected = selected
        self.isCovered = isCovered
        self.open = open
        _sheets = State(initialValue: UserSheets(users: users, groups: groups, session: session))
    }

    var body: some View {
        // The sheet hangs on something that stays when the list comes or goes.
        ZStack {
            if let list = users.list {
                page(UserListModel(list: list, filter: filter))
            } else if let problem = users.problem, !users.isLoading {
                ErrorView(error: problem) { Task { await users.load() } }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width < 360 } action: { isNarrow = $0 }
        .navigationTitle(Text(plain: Area.users.title))
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .toolbar {
            if session.allows(.create, .users), users.list != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await sheets.startNew(isServiceUser: filter.kind == .service, session) } } label: {
                        Label { Text(plain: NewUserView.title(isServiceUser: filter.kind == .service)) } icon: { Image(systemName: "plus") }
                    }
                    .disabled(sheets.isPreparing)
                }
            }
        }
        .sheet(item: $sheets.sheet, onDismiss: sheets.sheetGone) { sheet in
            switch sheet {
            case .new(let model): NewUserView(model: model, session: session, openInvites: { sheets.openInvites(session) }) { finish($0) }
            case .invites(let model): InvitesView(model: model, session: session) { sheets.sheet = nil }
            }
        }
        .showsReport(sheets.noticeCount, at: $position) {
            let reports = sheets.reports(in: session).flatMap { [$0.title] + $0.sentences }
            return reports.isEmpty && users.problem != nil ? [Self.notLoaded] : reports
        }
        .showsReport(session.reads.unseenCount, at: $position) { sheets.unseen(session).last.map { [UnseenSecret.title] + $0.sentences(in: session) } ?? [] }
        .task { if !sheets.hasAskedForAccount { await sheets.loadAccount(session) } }
    }

    private func finish(_ user: User?) {
        sheets.sheet = nil
        guard let user else { return }
        // The search or a filter could hide them.
        filter = UserFilter(kind: user.isServiceUser == true ? .service : .people)
        open(user.id)
    }

    private func page(_ model: UserListModel) -> some View {
        let visible = model.visible
        return Page {
            KindSwitch(model: model, filter: $filter)
            // The long one would shrink to fit, or end in "...".
            SearchField(
                typeSize.isAccessibilitySize || isNarrow
                    ? LocalizedStringResource("Search", comment: "In the search field above a list, when there is little room.")
                    : LocalizedStringResource("Search name or email", comment: "In the search field above the list of users."),
                text: $filter.text
            )
            StatusFilterBar(
                all: LocalizedStringResource("All", comment: "Filter that shows every entry of a list. Not the NetBird group of the same name."),
                statuses: UserFilter.Status.allCases, chosen: $filter.status, isCovered: isCovered, title: \.title, count: model.count
            ) { RoleMenu(roles: model.roles, role: $filter.role) }
            ForEach(Array(sheets.reports(in: session).enumerated()), id: \.offset) { ReportNotice(title: $0.element.title, sentences: $0.element.sentences) }
            UnseenNotices(unseen: sheets.unseen(session), session: session)
            if let problem = users.problem { NotLoaded(Self.notLoaded, problem: problem) }
            if let note = model.list.skippedNote {
                Notice { Text(plain: note) }
            }
            if filter.kind == .people, sheets.offersInvites(session) {
                Card {
                    Button { sheets.openInvites(session) } label: { NavigationRow(symbol: "envelope", title: Text(plain: InvitesView.title)) }
                        .buttonStyle(.plain)
                        .disabled(sheets.isPreparing)
                }
            }
            if visible.isEmpty {
                nothing(isFiltered: !filter.isEmpty)
            } else {
                Card {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { user in
                            if user.id != visible.first?.id { RowSeparator() }
                            Button { open(user.id) } label: { UserRow(user: user, isSelected: user.id == selected) }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(user.id == selected ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .scrollPosition($position)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await users.load() }
    }

    @ViewBuilder private func nothing(isFiltered: Bool) -> some View {
        if isFiltered {
            VStack(spacing: 8) {
                Text("No user matches", comment: "In place of the list of users, when the search or the filter finds none.")
                    .font(.headline)
                PlainButton(LocalizedStringResource("Show all users", comment: "Button that clears the search and the filter.")) { filter = UserFilter(kind: filter.kind) }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 32)
        } else {
            Group {
                switch filter.kind {
                case .people: Text("The server shows no users.", comment: "In place of the list of users.")
                case .service: Text("There are no service users in this network yet.", comment: "In place of the list of service users. They are for programs, not for people.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Which of the two lists is open. Not the picker of the system: it is lower than 44 points and does not grow with the text.
private struct KindSwitch: View {
    let model: UserListModel
    @Binding var filter: UserFilter
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(UserFilter.Kind.allCases, id: \.self) { kind in
                let isOn = filter.kind == kind
                // The filter of the other list could hide everything here.
                Button { if !isOn { filter = UserFilter(kind: kind, text: filter.text) } } label: {
                    HStack(spacing: 6) {
                        // Not by colour alone.
                        if isOn {
                            Image(systemName: "checkmark")
                                .font(.footnote.bold())
                                .accessibilityHidden(true)
                        }
                        Text(plain: kind.title)
                        Text(verbatim: model.count(of: kind).formatted())
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isOn ? Theme.accent : Theme.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(isOn ? Theme.soft : .clear, in: .rect(cornerRadius: Theme.cardRadius - 4))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
    }
}

private extension UserFilter.Kind {
    var title: LocalizedStringResource {
        switch self {
        case .people: Area.users.title
        case .service: LocalizedStringResource("Service Users", comment: "The list of users for programs, as in the NetBird dashboard. Do not translate.")
        }
    }
}

private struct RoleMenu: View {
    let roles: [String]
    @Binding var role: String?

    var body: some View {
        if !roles.isEmpty {
            Menu {
                Picker(selection: $role) {
                    Text("Every role", comment: "Choice in the filter that shows the users with any role.").tag(String?.none)
                    ForEach(roles, id: \.self) { Text(plain: UserRole.title($0)).tag(String?.some($0)) }
                } label: {
                    Text(plain: UserView.roleTitle)
                }
            } label: {
                FilterChip(isOn: role != nil) {
                    Text(plain: role.map(UserRole.title) ?? UserView.roleTitle)
                    Image(systemName: "chevron.down")
                        .font(.footnote.bold())
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(Text(plain: UserView.roleTitle))
            .accessibilityValue(role.map { Text(plain: UserRole.title($0)) } ?? Text("Every role", comment: "Choice in the filter that shows the users with any role."))
        }
    }
}

private struct UserRow: View {
    let user: User
    let isSelected: Bool

    var body: some View {
        RowLabel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: user.displayName)
                        .fontWeight(.medium)
                        .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
                    // Without a name the email is above already.
                    if let email = user.email, !email.isEmpty, email != user.displayName { detail(Text(name: email)) }
                    if let role = user.role { detail(Text(plain: UserRole.title(role))) }
                    UserStatusLabel(user: user)
                }
                // The lazy stack offers less height than large texts need, and they were cut off instead of wrapped.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .accessibilityHidden(true)
            }
        }
        .background(isSelected ? Theme.soft : .clear)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ text: Text) -> some View {
        text
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }
}

struct UserStatusLabel: View {
    let user: User

    var body: some View {
        switch user.state {
        case .active?: StatusLabel(UserFilter.Status.active.title, symbol: "circle.fill", tone: .positive)
        case .invited?: StatusLabel(UserFilter.Status.invited.title, symbol: "envelope", tone: .neutral)
        case .blocked?: StatusLabel(UserFilter.Status.blocked.title, symbol: "nosign", tone: .attention)
        case .pending?: StatusLabel(UserFilter.Status.pending.title, symbol: "hourglass", tone: .attention)
        // A status the app does not know is shown as it is.
        case nil: StatusLabel(
            user.status.flatMap { $0.isEmpty ? nil : .finished($0.withBreakPoints) }
                ?? LocalizedStringResource("Unknown", comment: "In place of something that the server does not tell, for example the state of a peer, a user, a policy or a setup key."),
            symbol: "questionmark.circle", tone: .neutral
        )
        }
    }
}

extension UserFilter.Status {
    var title: LocalizedStringResource {
        switch self {
        case .active: LocalizedStringResource("Active", comment: "State of a user, and the filter for it.")
        case .invited: LocalizedStringResource("Invited", comment: "State of a user who has not signed in yet, and the filter for it.")
        case .blocked: LocalizedStringResource("Blocked", comment: "State of a user without access, and the filter for it.")
        case .pending: LocalizedStringResource("Waiting for approval", comment: "State of a user who needs somebody to let them in, and the filter for it.")
        }
    }
}
