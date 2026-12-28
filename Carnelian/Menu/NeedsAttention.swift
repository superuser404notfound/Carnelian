import NetBirdKit

/// Something that waits for a decision.
struct AttentionItem: Identifiable, Equatable {
    var id: String { peerID }
    let peerID: Peer.ID
    let name: String
}

enum NeedsAttention {
    /// Peers whose login expired. The server also marks peers that never have to sign in again, those are fine.
    static func items(peers: [Peer]) -> [AttentionItem] {
        peers.filter { $0.isLoginExpirationEnabled == true && $0.isLoginExpired == true }
            .map { AttentionItem(peerID: $0.id, name: $0.name ?? $0.id) }
    }
}
