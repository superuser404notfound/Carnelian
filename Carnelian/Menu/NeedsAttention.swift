import NetBirdKit

/// Something that waits for a decision.
struct AttentionItem: Identifiable, Equatable {
    var id: String { peerID }
    let peerID: Peer.ID
    let name: String
}

enum NeedsAttention {
    /// Peers whose login expired.
    static func items(peers: [Peer]) -> [AttentionItem] {
        peers.filter(\.needsLogin).map { AttentionItem(peerID: $0.id, name: $0.displayName) }
    }
}
