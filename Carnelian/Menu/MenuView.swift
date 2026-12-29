import NetBirdKit
import SwiftUI

/// The screens of an open server: the menu on the iPhone, and a sidebar with list and detail on the iPad.
struct MenuView: View {
    let session: ServerSession
    let openServers, openSettings: () -> Void

    @State private var peers: PeerStore
    @State private var area: Area?
    @State private var selection: MenuSelection?
    @State private var filter = PeerFilter()
    /// The column to show where only one fits.
    @State private var column = NavigationSplitViewColumn.sidebar
    // Out here, because a column reports its own width.
    @Environment(\.horizontalSizeClass) private var width

    init(session: ServerSession, openServers: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.session = session
        self.openServers = openServers
        self.openSettings = openSettings
        _peers = State(initialValue: PeerStore(session: session))
        _area = State(initialValue: visibleAreas(for: session.user.permissions).first?.areas.first)
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            MenuList(
                session: session, peers: peers, selected: width == .compact ? nil : area,
                openServers: openServers, open: open, openExpired: openExpired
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
                case .users?, .groups?, .policies?, .setupKeys?, nil:
                    MessageView(symbol: "hand.raised", title: Self.nothingToShow)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // With a minimum of 300 or more an upright iPad mini folds the list away too, and only "No peer selected" stays.
            .navigationSplitViewColumnWidth(min: 280, ideal: 370)
        } detail: {
            Group {
                switch selection {
                case .peer(let id)?:
                    PeerView(id: id, peers: peers, session: session, isAlone: width == .compact, close: closeDetail)
                        .id(id)
                case .user?, .group?, nil:
                    MessageView(symbol: "display", title: LocalizedStringResource("No peer selected", comment: "On the iPad, next to the list of peers, before one is chosen. 'Peer' is a NetBird term."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Theme.accent)
        // Not on the menu itself, it would load again on every way back to it.
        .task { await peers.load() }
    }

    static let nothingToShow = LocalizedStringResource("Your NetBird user may not see anything that Carnelian can show.", comment: "In place of the menu rows, when the user's role gives no access.")

    private var selectedPeer: Peer.ID? {
        if case .peer(let id)? = selection { id } else { nil }
    }

    private func open(_ area: Area) {
        self.area = area
        filter = PeerFilter()
        column = .content
    }

    /// The list of the peers that have to sign in again, with one of them open next to it.
    private func openExpired(_ id: Peer.ID?) {
        open(.peers)
        filter.status = .loginExpired
        if let id { open(peer: id) }
    }

    private func closeDetail() {
        selection = nil
        if column == .detail { column = .content }
    }

    private func open(peer id: Peer.ID) {
        area = .peers
        selection = .peer(id)
        column = .detail
    }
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
    let selected: Area?
    let openServers: () -> Void
    let open: (Area) -> Void
    let openExpired: (Peer.ID?) -> Void

    private static let attentionLimit = 3

    private var sections: [AreaSection] { visibleAreas(for: session.user.permissions) }
    private var attention: [AttentionItem] { NeedsAttention.items(peers: peers.list?.items ?? []) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                // Without the peers nobody knows what needs attention, so an absent block would say too much.
                if let problem = peers.problem { NotLoaded(PeersView.notLoaded, problem: problem) }
                if !attention.isEmpty { attentionBlock }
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
        .refreshable { await peers.load() }
        .background(Theme.background)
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
                let items = attention
                ForEach(items.prefix(Self.attentionLimit)) { item in
                    if item != items.first { RowSeparator() }
                    Button { openExpired(item.peerID) } label: {
                        NavigationRow(
                            symbol: "exclamationmark.triangle",
                            title: Text(name: item.name),
                            subtitle: Text("Login expired", comment: "State of a peer that has to sign in to the network again.")
                        )
                    }
                    .buttonStyle(.plain)
                }
                if items.count > Self.attentionLimit {
                    RowSeparator()
                    ActionRow(LocalizedStringResource("\(items.count - Self.attentionLimit) more", comment: "Last row of a shortened list. The placeholder is the number of entries that are left out.")) { openExpired(nil) }
                }
            }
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
        guard area == .peers, let list = peers.list?.items else { return nil }
        let online = list.count { $0.isConnected == true }
        return Text("\(online) of \(list.count) online", comment: "Next to 'Peers' in the menu. Two numbers, for example 11 of 14 online.")
    }
}
