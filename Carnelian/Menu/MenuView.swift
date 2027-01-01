import NetBirdKit
import SwiftUI

/// The screens of an open server: the menu on the iPhone, and a sidebar with list and detail on the iPad.
struct MenuView: View {
    let session: ServerSession
    let openServers, openSettings: () -> Void

    @State private var peers: PeerStore
    @State private var users: UserStore
    @State private var groups: GroupStore
    @State private var policies: PolicyStore
    @State private var setupKeys: SetupKeyStore
    @State private var place: MenuPlace
    @State private var detailPage = DetailPage()
    // Out here, because a column reports its own width.
    @Environment(\.horizontalSizeClass) private var width

    init(session: ServerSession, openServers: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.session = session
        self.openServers = openServers
        self.openSettings = openSettings
        _peers = State(initialValue: PeerStore(session: session))
        _users = State(initialValue: UserStore(session: session))
        _groups = State(initialValue: GroupStore(session: session))
        _policies = State(initialValue: PolicyStore(session: session))
        _setupKeys = State(initialValue: SetupKeyStore(session: session))
        _place = State(initialValue: MenuPlace(area: visibleAreas(for: session.user.permissions).first?.areas.first))
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $place.column) {
            MenuList(
                session: session, peers: peers, users: users, groups: groups, policies: policies, setupKeys: setupKeys, selected: width == .compact ? nil : place.area,
                openServers: openServers, open: { place.open($0); load($0) }, openExpired: { place.openExpired($0, in: peers.list) },
                openWaiting: { place.openWaiting($0, in: users.list); load(.users) }, openExpiring: { place.openExpiring($0, in: setupKeys.list); load(.setupKeys) }
            )
            .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 380)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { SettingsButton(action: openSettings) }
        } content: {
            Group {
                switch place.area {
                case .peers?:
                    PeersView(
                        peers: peers, filter: $place.filter, selected: width == .compact ? nil : selectedPeer,
                        isCovered: width == .compact && place.column != .content, open: { place.open(.peer($0)) }
                    )
                case .users?:
                    UsersView(
                        users: users, groups: groups, session: session, filter: $place.userFilter, selected: width == .compact ? nil : selectedUser,
                        isCovered: width == .compact && place.column != .content, open: { place.open(.user($0)) }
                    )
                case .groups?:
                    GroupsView(
                        groups: groups, peers: peers, session: session, selected: width == .compact ? nil : selectedGroup, open: { place.open(.group($0)) }
                    )
                case .policies?:
                    PoliciesView(
                        policies: policies, groups: groups, peers: peers, session: session, filter: $place.policyFilter, selected: width == .compact ? nil : selectedPolicy,
                        isCovered: width == .compact && place.column != .content, open: { place.open(.policy($0)) }, openNew: { place.open(newPolicy: $0) }
                    )
                case .setupKeys?:
                    SetupKeysView(
                        keys: setupKeys, groups: groups, session: session, filter: $place.setupKeyFilter, selected: width == .compact ? nil : selectedSetupKey,
                        isCovered: width == .compact && place.column != .content, open: { place.open(.setupKey($0)) }, openNew: { place.open(newSetupKey: $0) }
                    )
                case nil:
                    MessageView(symbol: "hand.raised", title: Self.nothingToShow)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // With a minimum of 300 or more an upright iPad mini folds the list away too, and only "No peer selected" stays.
            .navigationSplitViewColumnWidth(min: 280, ideal: 370)
        } detail: {
            NavigationStack(path: $place.path) {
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
            await policies.load()
            await setupKeys.load()
        }
    }

    static let nothingToShow = LocalizedStringResource("Your NetBird user is not allowed to see anything that Carnelian can show.", comment: "In place of the menu rows, when the user's role gives no access.")

    private var selectedPeer: Peer.ID? {
        if case .peer(let id)? = place.selection { id } else { nil }
    }

    private var selectedUser: User.ID? {
        if case .user(let id)? = place.selection { id } else { nil }
    }

    private var selectedGroup: NetBirdGroup.ID? {
        if case .group(let id)? = place.selection { id } else { nil }
    }

    private var selectedPolicy: Policy.ID? {
        if case .policy(let id)? = place.selection { id } else { nil }
    }

    private var selectedSetupKey: SetupKey.ID? {
        if case .setupKey(let id)? = place.selection { id } else { nil }
    }

    /// Next to a list stands only what belongs to it.
    @ViewBuilder private var detail: some View {
        switch (place.area, place.selection) {
        case (.peers?, .peer?), (.users?, .user?), (.groups?, .group?), (.policies?, .policy?), (.setupKeys?, .setupKey?):
            if let selection = place.selection { page(selection, isAlone: width == .compact) }
        case (.users?, _):
            MessageView(symbol: Area.users.symbol, title: LocalizedStringResource("No user selected", comment: "On the iPad, next to the list of users, before one is chosen. 'User' is an ordinary word here, translate it."))
        case (.groups?, _):
            MessageView(symbol: Area.groups.symbol, title: LocalizedStringResource("No group selected", comment: "On the iPad, next to the list of groups, before one is chosen. 'Group' is an ordinary word here, translate it."))
        case (.policies?, _):
            MessageView(symbol: Area.policies.symbol, title: LocalizedStringResource("No policy selected", comment: "On the iPad, next to the list of policies, before one is chosen. 'Policy' is a NetBird term."))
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
            GroupView(id: id, groups: groups, peers: peers, session: session, isAlone: isAlone, openPeer: { place.path.append(.peer($0)) }, openPolicy: { place.path.append(.policy($0)) }, close: closeDetail)
                .id(id)
                .background(Theme.background)
        case .user(let id):
            UserView(id: id, users: users, peers: peers, groups: groups, session: session, isAlone: isAlone, openPeer: { place.path.append(.peer($0)) }, close: closeDetail)
                .id(id)
                .background(Theme.background)
        case .policy(let id):
            PolicyView(
                id: id, policies: policies, groups: groups, peers: peers, session: session, isAlone: isAlone,
                openGroup: { place.path.append(.group($0)) }, openPeer: { place.path.append(.peer($0)) },
                close: { if place.close(deleted: .policy(id)) { showList() } }
            )
            .id(id)
            .background(Theme.background)
        case .setupKey(let id):
            SetupKeyView(id: id, keys: setupKeys, groups: groups, session: session, isAlone: isAlone, openGroup: { place.path.append(.group($0)) }, close: closeDetail)
                .id(id)
                .background(Theme.background)
        }
    }

    private func load(_ area: Area) {
        switch area {
        // A change to a peer can change its groups.
        case .groups: Task { await groups.load() }
        case .users: Task { await users.load() }
        case .setupKeys: Task { await setupKeys.load() }
        case .policies: Task { await policies.load() }
        case .peers: break
        }
    }

    private func closeDetail() {
        guard place.path.isEmpty else {
            place.path.removeLast()
            return
        }
        place.selection = nil
        showList()
    }

    private func showList() {
        if width == .compact, detailPage.goBack() { return }
        if place.column == .detail { place.column = .content }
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
    let policies: PolicyStore
    let setupKeys: SetupKeyStore
    let selected: Area?
    let openServers: () -> Void
    let open: (Area) -> Void
    let openExpired: (Peer.ID?) -> Void
    let openWaiting: (User.ID?) -> Void
    let openExpiring: (SetupKey.ID?) -> Void

    private var sections: [AreaSection] { visibleAreas(for: session.user.permissions) }
    private var expired: [AttentionItem] { NeedsAttention.expired(peers.list?.items ?? []) }
    private var waiting: WaitingUsers { NeedsAttention.waitingRows(users.list?.items ?? [], isOld: users.problem != nil) }
    private var expiring: [AttentionItem] { NeedsAttention.expiring(setupKeys.list?.items ?? []) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                // Without them nobody knows what needs attention, so an absent block would say too much.
                notLoaded
                if !isNobodyWaiting || !expired.isEmpty || !expiring.isEmpty { attentionBlock }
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
            await policies.load()
            await setupKeys.load()
        }
        .background(Theme.background)
    }

    /// Usually all fail for the same reason, and that is said once.
    @ViewBuilder private var notLoaded: some View {
        if let problem = peers.problem, problem == users.problem, problem == setupKeys.problem {
            NotLoaded(LocalizedStringResource("Peers, users and setup keys not loaded", comment: "Title of a notice in the menu. The reason follows. 'Peers' and 'setup keys' are NetBird terms, do not translate them. 'Users' is an ordinary word here, translate it."), problem: problem)
        } else {
            peersAndUsersNotLoaded
            if let problem = setupKeys.problem { NotLoaded(SetupKeysView.notLoaded, problem: problem) }
        }
    }

    @ViewBuilder private var peersAndUsersNotLoaded: some View {
        if let problem = peers.problem, problem == users.problem {
            NotLoaded(LocalizedStringResource("Peers and users not loaded", comment: "Title of a notice in the menu. The reason follows. 'Peers' is a NetBird term, do not translate it. 'Users' is an ordinary word here, translate it."), problem: problem)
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
                waitingRows
                if !isNobodyWaiting, !expired.isEmpty { RowSeparator() }
                attentionRows(expired, isOld: peers.problem != nil, symbol: "exclamationmark.triangle", subtitle: PeerFilter.Status.loginExpired.title, openAll: { openExpired(nil) })
                if !expiring.isEmpty, !isNobodyWaiting || !expired.isEmpty { RowSeparator() }
                attentionRows(
                    expiring, isOld: setupKeys.problem != nil, symbol: "key", subtitle: LocalizedStringResource("Expires within three days", comment: "Below the name of a setup key in the menu, under 'Needs attention'."),
                    openAll: { openExpiring(nil) }
                )
            }
        }
    }

    private var isNobodyWaiting: Bool { waiting == .each([]) }

    @ViewBuilder private var waitingRows: some View {
        switch waiting {
        case .each(let items): attentionRows(items, isOld: users.problem != nil, symbol: "hourglass", subtitle: UserFilter.Status.pending.title, openAll: { openWaiting(nil) })
        case .folded(let count):
            Button { openWaiting(nil) } label: {
                NavigationRow(
                    symbol: "hourglass", title: Text("Users waiting for approval", comment: "Row in the menu, under 'Needs attention', in place of three or more users. Their number comes next to it. The row is narrow, so 'waiting users' is enough."),
                    detail: count.map { Text(verbatim: $0.formatted()) }
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// Each kind is shortened by itself, because its last row leads to its own list.
    @ViewBuilder private func attentionRows(_ items: [AttentionItem], isOld: Bool, symbol: String, subtitle: LocalizedStringResource, openAll: @escaping () -> Void) -> some View {
        ForEach(items.prefix(NeedsAttention.limit)) { item in
            if item != items.first { RowSeparator() }
            Button { open(item) } label: {
                NavigationRow(symbol: symbol, title: Text(name: item.name), subtitle: Text(plain: subtitle))
            }
            .buttonStyle(.plain)
        }
        if case .more(let count) = NeedsAttention.rest(of: items, isOld: isOld) {
            RowSeparator()
            ActionRow(
                count.map { LocalizedStringResource("\($0) more", comment: "Last row of a shortened list. The placeholder is the number of entries that are left out, for example '12 more'. English needs no plural forms here. Add them if your language does.") }
                    ?? LocalizedStringResource("More", comment: "Last row of a shortened list, in place of '12 more' when the app does not know how many entries are left out. It opens the whole list."),
                action: openAll
            )
        }
    }

    private func open(_ item: AttentionItem) {
        switch item.target {
        case .user(let id): openWaiting(id)
        case .peer(let id): openExpired(id)
        case .setupKey(let id): openExpiring(id)
        case .group, .policy: break
        }
    }

    private func rows(_ areas: [Area]) -> some View {
        Card {
            ForEach(areas, id: \.self) { area in
                if area != areas.first { RowSeparator() }
                Button { open(area) } label: {
                    NavigationRow(symbol: area.symbol, title: Text(plain: area.title), detail: count(area), detailCanWrap: area == .peers, isSelected: area == selected)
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
        if area == .policies, policies.problem == nil, let list = policies.list?.items { return Text(verbatim: list.count.formatted()) }
        if area == .setupKeys, setupKeys.problem == nil, let list = setupKeys.list?.items { return Text(verbatim: list.count.formatted()) }
        guard area == .peers, let list = peers.list?.items else { return nil }
        let online = list.count { $0.isConnected == true }
        return Text("\(online) of \(list.count) online", comment: "Next to 'Peers' in the menu. Two numbers, for example 11 of 14 online.")
    }
}
