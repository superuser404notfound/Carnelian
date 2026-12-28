import NetBirdKit
import SwiftUI

/// The screens of an open server: the menu on the iPhone, and a sidebar with list and detail on the iPad.
struct MenuView: View {
    let session: ServerSession
    let openServers, openSettings: () -> Void

    @State private var peers: PeerStore
    @State private var area: Area?
    @State private var peerID: Peer.ID?
    /// The column to show where only one fits.
    @State private var column = NavigationSplitViewColumn.sidebar
    // Out here, because a column reports its own width.
    @Environment(\.horizontalSizeClass) private var width

    init(session: ServerSession, openServers: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.session = session
        self.openServers = openServers
        self.openSettings = openSettings
        _peers = State(initialValue: PeerStore(repository: PeerRepository(client: session.client)))
        _area = State(initialValue: visibleAreas(for: session.user.permissions).first?.areas.first)
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            MenuList(
                session: session, peers: peers, selected: width == .compact ? nil : area,
                openServers: openServers, open: open, openPeer: open(peer:)
            )
            .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 380)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { SettingsButton(action: openSettings) }
        } content: {
            Group {
                switch area {
                case .peers?:
                    PeersView(peers: peers, selected: peerID, open: open(peer:))
                case .users?, .groups?, .policies?, .setupKeys?, nil:
                    MessageView(symbol: "hand.raised", title: Self.nothingToShow)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationSplitViewColumnWidth(min: 320, ideal: 370)
        } detail: {
            PeerView(peer: peers.list?.items.first { $0.id == peerID })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Theme.accent)
        // Not on the menu itself, it would load again on every way back to it.
        .task {
            if session.allows(.read, .peers) { await peers.load() }
        }
    }

    static let nothingToShow = LocalizedStringResource("Your NetBird user may not see anything that Carnelian can show.", comment: "In place of the menu rows, when the user's role gives no access.")

    private func open(_ area: Area) {
        self.area = area
        column = .content
    }

    private func open(peer id: Peer.ID) {
        area = .peers
        peerID = id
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
    let openPeer: (Peer.ID) -> Void

    private static let attentionLimit = 3

    private var sections: [AreaSection] { visibleAreas(for: session.user.permissions) }
    private var attention: [AttentionItem] { NeedsAttention.items(peers: peers.list?.items ?? []) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let problem = peers.problem { loadingFailed(ErrorText(problem)) }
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

    /// Without the peers nobody knows what needs attention, so an absent block would say too much.
    private func loadingFailed(_ text: ErrorText) -> some View {
        Notice {
            Text("Peers not loaded", comment: "Title of a notice in the menu. The reason follows. 'Peers' is a NetBird term.")
                .font(.headline)
            Text(plain: text.advice)
            if let quote = text.quote { Text(verbatim: quote) }
        }
    }

    private var attentionBlock: some View {
        SettingsSection(title: LocalizedStringResource("Needs attention", comment: "Heading in the menu above things that wait for a decision.")) {
            Card {
                let items = attention
                ForEach(items.prefix(Self.attentionLimit)) { item in
                    if item != items.first { RowSeparator() }
                    Button { openPeer(item.peerID) } label: {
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
                    ActionRow(LocalizedStringResource("\(items.count - Self.attentionLimit) more", comment: "Last row of a shortened list. The placeholder is the number of entries that are left out.")) { open(.peers) }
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
