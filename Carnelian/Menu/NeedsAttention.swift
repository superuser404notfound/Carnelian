import NetBirdKit

/// Something that waits for a decision.
struct AttentionItem: Identifiable, Equatable {
    var id: MenuSelection { target }
    /// The page to open for it.
    let target: MenuSelection
    let name: String
}

enum NeedsAttention {
    /// Users who wait for approval, in the order of the list.
    static func waiting(_ users: [User]) -> [AttentionItem] {
        users.filter { $0.isPending == true }
            .sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
            .map { AttentionItem(target: .user($0.id), name: $0.displayName) }
    }

    /// Peers whose login expired.
    static func expired(_ peers: [Peer]) -> [AttentionItem] {
        peers.filter(\.needsLogin).map { AttentionItem(target: .peer($0.id), name: $0.displayName) }
    }
}
