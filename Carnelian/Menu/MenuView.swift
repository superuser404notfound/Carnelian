import NetBirdKit
import SwiftUI

/// The screens of an open server: the menu on the iPhone, and a sidebar with list and detail on the iPad.
struct MenuView: View {
    let session: ServerSession
    let openServers, openSettings: () -> Void

    @State private var peers: PeerStore
    @State private var users: UserStore
    @State private var groups: GroupStore
    @State private var setupKeys: SetupKeyStore
    @State private var area: Area?
    /// Stays while another area is open.
    @State private var selection: MenuSelection?
    /// What was opened from the page of the selection, so the way back leads there.
    @State private var path: [MenuSelection] = []
    @State private var filter = PeerFilter()
    @State private var userFilter = UserFilter()
    @State private var setupKeyFilter = SetupKeyFilter()
    @State private var detailPage = DetailPage()
    /// The column to show where only one fits.
    @State private var column = NavigationSplitViewColumn.sidebar
    // Out here, because a column reports its own width.
    @Environment(\.horizontalSizeClass) private var width

    init(session: ServerSession, openServers: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.session = session
        self.openServers = openServers
        self.openSettings = openSettings
        _peers = State(initialValue: PeerStore(session: session))
        _users = State(initialValue: UserStore(session: session))
        _groups = State(initialValue: GroupStore(session: session))
        _setupKeys = State(initialValue: SetupKeyStore(session: session))
        _area = State(initialValue: visibleAreas(for: session.user.permissions).first?.areas.first)
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            MenuList(
                session: session, peers: peers, users: users, groups: groups, setupKeys: setupKeys, selected: width == .compact ? nil : area,
                openServers: openServers, open: open, openExpired: openExpired, openWaiting: openWaiting, openExpiring: openExpiring
            )
            .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 380)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { SettingsButton(action: openSettings) }
        } content: {
            Group {
                switch area {
                case .peers?:
                    PeersView(
                        peers: peers, filter: $filter, selected: width == .compact ? nil : selectedPeer,
                        isCovered: width == .compact && column != .content, open: open(peer:)
                    )
                case .users?:
                    UsersView(
                        users: users, groups: groups, session: session, filter: $userFilter, selected: width == .compact ? nil : selectedUser,
                        isCovered: width == .compact && column != .content, open: open(user:)
                    )
                case .groups?:
                    GroupsView(
                        groups: groups, peers: peers, session: session, selected: width == .compact ? nil : selectedGroup, open: open(group:)
                    )
                case .setupKeys?:
                    SetupKeysView(
                        keys: setupKeys, groups: groups, session: session, filter: $setupKeyFilter, selected: width == .compact ? nil : selectedSetupKey,
                        isCovered: width == .compact && column != .content, open: open(setupKey:)
                    )
                case .policies?, nil:
                    MessageView(symbol: "hand.raised", title: Self.nothingToShow)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // With a minimum of 300 or more an upright iPad mini folds the list away too, and only "No peer selected" stays.
            .navigationSplitViewColumnWidth(min: 280, ideal: 370)
        } detail: {
            NavigationStack(path: $path) {
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.background)
                    .background { DetailPageFinder(page: detailPage) }
                    .navigationDestination(for: MenuSelection.self) { page($0, isAlone: true) }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Theme.accent)
        // Not on the menu itself, it would load again on every way back to it.
        .task {
            await peers.load()
            await users.load()
            await groups.load()
            await setupKeys.load()
        }
    }

    static let nothingToShow = LocalizedStringResource("Your NetBird user may not see anything that Carnelian can show.", comment: "In place of the menu rows, when the user's role gives no access.")

    private var selectedPeer: Peer.ID? {
        if case .peer(let id)? = selection { id } else { nil }
    }

    private var selectedUser: User.ID? {
        if case .user(let id)? = selection { id } else { nil }
    }

    private var selectedGroup: NetBirdGroup.ID? {
        if case .group(let id)? = selection { id } else { nil }
    }

    private var selectedSetupKey: SetupKey.ID? {
        if case .setupKey(let id)? = selection { id } else { nil }
    }

    /// Next to a list stands only what belongs to it.
    @ViewBuilder private var detail: some View {
        switch (area, selection) {
        case (.peers?, .peer?), (.users?, .user?), (.groups?, .group?), (.setupKeys?, .setupKey?):
            if let selection { page(selection, isAlone: width == .compact) }
        case (.users?, _):
            MessageView(symbol: Area.users.symbol, title: LocalizedStringResource("No user selected", comment: "On the iPad, next to the list of users, before one is chosen. 'User' is a NetBird term."))
        case (.groups?, _):
            MessageView(symbol: Area.groups.symbol, title: LocalizedStringResource("No group selected", comment: "On the iPad, next to the list of groups, before one is chosen. 'Group' is a NetBird term."))
        case (.setupKeys?, _):
            MessageView(symbol: Area.setupKeys.symbol, title: LocalizedStringResource("No setup key selected", comment: "On the iPad, next to the list of setup keys, before one is chosen. 'Setup key' is a NetBird term."))
        default:
            MessageView(symbol: Area.peers.symbol, title: LocalizedStringResource("No peer selected", comment: "On the iPad, next to the list of peers, before one is chosen. 'Peer' is a NetBird term."))
        }
    }

    @ViewBuilder private func page(_ selection: MenuSelection, isAlone: Bool) -> some View {
        switch selection {
        case .peer(let id):
            PeerView(id: id, peers: peers, session: session, isAlone: isAlone, close: closeDetail)
                .id(id)
                .background(Theme.background)
        case .group(let id):
            GroupView(id: id, groups: groups, peers: peers, session: session, isAlone: isAlone, openPeer: { path.append(.peer($0)) }, close: closeDetail)
                .id(id)
                .background(Theme.background)
        case .user(let id):
            UserView(id: id, users: users, peers: peers, groups: groups, session: session, isAlone: isAlone, openPeer: { path.append(.peer($0)) }, close: closeDetail)
                .id(id)
                .background(Theme.background)
        case .setupKey(let id):
            SetupKeyView(id: id, keys: setupKeys, groups: groups, session: session, isAlone: isAlone, openGroup: { path.append(.group($0)) }, close: closeDetail)
                .id(id)
                .background(Theme.background)
        }
    }

    private func open(_ area: Area) {
        self.area = area
        filter = PeerFilter()
        userFilter = UserFilter()
        setupKeyFilter = SetupKeyFilter()
        path = []
        column = .content
        // A change to a peer can change its groups.
        if area == .groups { Task { await groups.load() } }
        if area == .users { Task { await users.load() } }
        if area == .setupKeys { Task { await setupKeys.load() } }
    }

    /// The list of the users who wait for approval, with one of them open next to it.
    private func openWaiting(_ id: User.ID?) {
        open(.users)
        userFilter.status = .pending
        if let id { open(user: id) }
    }

    /// The list of the peers that have to sign in again, with one of them open next to it.
    private func openExpired(_ id: Peer.ID?) {
        open(.peers)
        filter.status = .loginExpired
        if let id { open(peer: id) }
    }

    /// The list of the setup keys that still work, with one of them open next to it.
    private func openExpiring(_ id: SetupKey.ID?) {
        open(.setupKeys)
        setupKeyFilter.status = .valid
        if let id { open(setupKey: id) }
    }

    private func closeDetail() {
        guard path.isEmpty else {
            path.removeLast()
            return
        }
        selection = nil
        if width == .compact, detailPage.goBack() { return }
        if column == .detail { column = .content }
    }

    private func open(peer id: Peer.ID) {
        area = .peers
        selection = .peer(id)
        path = []
        column = .detail
    }

    private func open(user id: User.ID) {
        selection = .user(id)
        path = []
        column = .detail
    }

    private func open(setupKey id: SetupKey.ID) {
        selection = .setupKey(id)
        path = []
        column = .detail
    }

    private func open(group id: NetBirdGroup.ID) {
        selection = .group(id)
        path = []
        column = .detail
    }
}

/// The way back from the detail to its list, where only one column fits.
///
/// Once a page was pushed on top of the detail and popped again, SwiftUI takes the list for shown already. A new value
/// for `preferredCompactColumn` and `dismiss` both do nothing then, only the back button still works. So this does what
/// the button does. Seen on iOS 27.2.
private final class DetailPage {
    weak var controller: UIViewController?

    /// False if there is no page to go back from.
    func goBack() -> Bool {
        guard let navigation = controller?.navigationController, navigation.viewControllers.count > 1 else { return false }
        navigation.popViewController(animated: true)
        return true
    }
}

private struct DetailPageFinder: UIViewControllerRepresentable {
    let page: DetailPage

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        page.controller = controller
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

/// The gear that leads to the app's own settings.
struct SettingsButton: ToolbarContent {
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(action: action) {
                Label {
                    Text("App settings", comment: "Title of the app's own settings, and the button that opens them. Not NetBird's settings.")
                } icon: {
                    Image(systemName: "gearshape")
                }
            }
        }
    }
}

private struct MenuList: View {
    let session: ServerSession
    let peers: PeerStore
    let users: UserStore
    let groups: GroupStore
    let setupKeys: SetupKeyStore
    let selected: Area?
    let openServers: () -> Void
    let open: (Area) -> Void
    let openExpired: (Peer.ID?) -> Void
    let openWaiting: (User.ID?) -> Void
    let openExpiring: (SetupKey.ID?) -> Void

    private static let attentionLimit = 3

    private var sections: [AreaSection] { visibleAreas(for: session.user.permissions) }
    private var expired: [AttentionItem] { NeedsAttention.expired(peers.list?.items ?? []) }
    private var waiting: [AttentionItem] { NeedsAttention.waiting(users.list?.items ?? []) }
    private var expiring: [AttentionItem] { NeedsAttention.expiring(setupKeys.list?.items ?? []) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                // Without them nobody knows what needs attention, so an absent block would say too much.
                notLoaded
                if !waiting.isEmpty || !expired.isEmpty || !expiring.isEmpty { attentionBlock }
                ForEach(sections) { section in
                    if let title = section.title {
                        SettingsSection(title: title) { rows(section.areas) }
                    } else {
                        rows(section.areas)
                    }
                }
                if sections.isEmpty { Text(plain: MenuView.nothingToShow) }
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .refreshable {
            await peers.load()
            await users.load()
            await groups.load()
            await setupKeys.load()
        }
        .background(Theme.background)
    }

    /// Usually all fail for the same reason, and that is said once.
    @ViewBuilder private var notLoaded: some View {
        if let problem = peers.problem, problem == users.problem, problem == setupKeys.problem {
            NotLoaded(LocalizedStringResource("Peers, users and setup keys not loaded", comment: "Title of a notice in the menu. The reason follows. All three are NetBird terms."), problem: problem)
        } else {
            peersAndUsersNotLoaded
            if let problem = setupKeys.problem { NotLoaded(SetupKeysView.notLoaded, problem: problem) }
        }
    }

    @ViewBuilder private var peersAndUsersNotLoaded: some View {
        if let problem = peers.problem, problem == users.problem {
            NotLoaded(LocalizedStringResource("Peers and users not loaded", comment: "Title of a notice in the menu. The reason follows. 'Peers' and 'users' are NetBird terms."), problem: problem)
        } else {
            if let problem = peers.problem { NotLoaded(PeersView.notLoaded, problem: problem) }
            if let problem = users.problem { NotLoaded(UsersView.notLoaded, problem: problem) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: openServers) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(name: session.server.name)
                            .font(.title.bold())
                        Image(systemName: "chevron.down")
                            .font(.subheadline.bold())
                            .foregroundStyle(Theme.secondaryInk)
                            .accessibilityHidden(true)
                    }
                    if session.server.name != session.server.address.host {
                        Text(name: session.server.address.origin)
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Switches to another server", comment: "VoiceOver hint on the name of the open server at the top of the menu."))
            if session.isReadOnly {
                StatusLabel(LocalizedStringResource("Read-only mode", comment: "Name of the switch that keeps the app from changing anything on a server, and the note in the menu while it is on."), symbol: "lock", tone: .neutral)
            }
        }
        .padding(.horizontal, 14)
    }

    private var attentionBlock: some View {
        SettingsSection(title: LocalizedStringResource("Needs attention", comment: "Heading in the menu above things that wait for a decision.")) {
            Card {
                attentionRows(waiting, symbol: "hourglass", subtitle: UserFilter.Status.pending.title, openAll: { openWaiting(nil) })
                if !waiting.isEmpty, !expired.isEmpty { RowSeparator() }
                attentionRows(expired, symbol: "exclamationmark.triangle", subtitle: PeerFilter.Status.loginExpired.title, openAll: { openExpired(nil) })
                if !expiring.isEmpty, !waiting.isEmpty || !expired.isEmpty { RowSeparator() }
                attentionRows(
                    expiring, symbol: "key", subtitle: LocalizedStringResource("Expires within a week", comment: "Below the name of a setup key in the menu, under 'Needs attention'."),
                    openAll: { openExpiring(nil) }
                )
            }
        }
    }

    /// Each kind is shortened by itself, because its last row leads to its own list.
    @ViewBuilder private func attentionRows(_ items: [AttentionItem], symbol: String, subtitle: LocalizedStringResource, openAll: @escaping () -> Void) -> some View {
        ForEach(items.prefix(Self.attentionLimit)) { item in
            if item != items.first { RowSeparator() }
            Button { open(item) } label: {
                NavigationRow(symbol: symbol, title: Text(name: item.name), subtitle: Text(plain: subtitle))
            }
            .buttonStyle(.plain)
        }
        if items.count > Self.attentionLimit {
            RowSeparator()
            ActionRow(LocalizedStringResource("\(items.count - Self.attentionLimit) more", comment: "Last row of a shortened list. The placeholder is the number of entries that are left out."), action: openAll)
        }
    }

    private func open(_ item: AttentionItem) {
        switch item.target {
        case .user(let id): openWaiting(id)
        case .peer(let id): openExpired(id)
        case .setupKey(let id): openExpiring(id)
        case .group: break
        }
    }

    private func rows(_ areas: [Area]) -> some View {
        Card {
            ForEach(areas, id: \.self) { area in
                if area != areas.first { RowSeparator() }
                Button { open(area) } label: {
                    NavigationRow(symbol: area.symbol, title: Text(plain: area.title), detail: count(area), isSelected: area == selected)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(area == selected ? .isSelected : [])
            }
        }
    }

    private func count(_ area: Area) -> Text? {
        // An old number could be wrong, and only the list says that it is old.
        if area == .users, users.problem == nil, let list = users.list { return Text(verbatim: UserListModel(list: list).count(of: .people).formatted()) }
        if area == .groups, groups.problem == nil, let list = groups.list?.items { return Text(verbatim: list.count.formatted()) }
        if area == .setupKeys, setupKeys.problem == nil, let list = setupKeys.list?.items { return Text(verbatim: list.count.formatted()) }
        guard area == .peers, let list = peers.list?.items else { return nil }
        let online = list.count { $0.isConnected == true }
        return Text("\(online) of \(list.count) online", comment: "Next to 'Peers' in the menu. Two numbers, for example 11 of 14 online.")
    }
}
