import Foundation
import NetBirdKit

/// Something that waits for a decision.
struct AttentionItem: Identifiable, Equatable {
    var id: MenuSelection { target }
    /// The page to open for it.
    let target: MenuSelection
    let name: String
}

/// The users who wait for approval, as the menu shows them.
enum WaitingUsers: Equatable {
    case each([AttentionItem])
    /// Nil if the number is old and could be wrong.
    case folded(Int?)
}

/// What the last row of a shortened kind says.
enum AttentionRest: Equatable {
    case none
    /// How many are left out. Nil if the number is old and could be wrong.
    case more(Int?)
}

enum NeedsAttention {
    /// How many of one kind have a row of their own.
    static let limit = 3

    static func rest(of items: [AttentionItem], isOld: Bool) -> AttentionRest {
        items.count > limit ? .more(isOld ? nil : items.count - limit) : .none
    }

    /// From three on they are one row, or they would push the areas of the menu out of sight.
    static func waitingRows(_ users: [User], isOld: Bool) -> WaitingUsers {
        let waiting = waiting(users)
        return waiting.count < 3 ? .each(waiting) : .folded(isOld ? nil : waiting.count)
    }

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

    /// Setup keys that work now and expire within three days, the next one first. A new key lasts seven by default, and it would be in here at once.
    static func expiring(_ keys: [SetupKey], now: Date = .now) -> [AttentionItem] {
        let end = now.addingTimeInterval(3 * 86_400)
        let soon: [(key: SetupKey, date: Date)] = keys.compactMap { key in
            guard key.status(now: now) == .valid, let date = key.expiresAt, date <= end else { return nil }
            return (key, date)
        }
        return soon.sorted { $0.date == $1.date ? $0.key.id < $1.key.id : $0.date < $1.date }
            .map { AttentionItem(target: .setupKey($0.key.id), name: $0.key.displayName) }
    }
}
