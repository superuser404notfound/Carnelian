import NetBirdKit
import SwiftUI

// Stand-ins, only to give the menu something to lead to. The real list and the real page of a peer replace them.

struct PeersView: View {
    let peers: PeerStore
    let selected: Peer.ID?
    let open: (Peer.ID) -> Void

    var body: some View {
        Group {
            if let list = peers.list?.items {
                Page {
                    if !list.isEmpty {
                        Card {
                            ForEach(list) { peer in
                                if peer.id != list.first?.id { RowSeparator() }
                                Button { open(peer.id) } label: {
                                    NavigationRow(title: Text(name: peer.name ?? peer.id), isSelected: peer.id == selected)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .refreshable { await peers.load() }
            } else if let problem = peers.problem, !peers.isLoading {
                ErrorView(error: problem) { Task { await peers.load() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(Text(plain: Area.peers.title))
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
    }
}

struct PeerView: View {
    let peer: Peer?

    var body: some View {
        if let peer {
            Page {
                Text(name: peer.name ?? peer.id)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
            }
        } else {
            MessageView(symbol: "display", title: LocalizedStringResource("No peer selected", comment: "On the iPad, next to the list of peers, before one is chosen. 'Peer' is a NetBird term."))
        }
    }
}
