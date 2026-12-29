import Foundation
import NetBirdKit

struct UserFilter: Equatable {
    /// The two lists of the dashboard.
    nonisolated enum Kind: CaseIterable {
        case people, service
    }

    nonisolated enum Status: CaseIterable {
        case active, invited, blocked, pending
    }

    var kind = Kind.people
    var status: Status?
    var role: String?
    var text = ""

    /// The kind is no filter, one of the two lists is always open.
    var isEmpty: Bool { status == nil && role == nil && words.isEmpty }

    private var words: [Substring] { text.split(whereSeparator: \.isWhitespace) }

    /// Every word has to be somewhere in the name or the email.
    func matches(_ user: User) -> Bool {
        guard user.kind == kind else { return false }
        if let status, user.state != status { return false }
        if let role, user.role != role { return false }
        let places = [user.name, user.email].compactMap(\.self)
        return words.allSatisfy { word in places.contains { $0.localizedStandardContains(word) } }
    }
}

extension User {
    var displayName: String { [name, email].compactMap(\.self).first { !$0.isEmpty } ?? id }

    var kind: UserFilter.Kind { isServiceUser == true ? .service : .people }

    /// Whoever waits for approval waits, whatever else the server says about them. Nil for a status the app does not know.
    var state: UserFilter.Status? {
        if isPending == true { return .pending }
        if isBlocked == true { return .blocked }
        return switch status {
        case "active": .active
        case "invited": .invited
        case "blocked": .blocked
        default: nil
        }
    }
}

/// What the list of users shows for a filter.
struct UserListModel {
    let list: ModelList<User>
    var filter = UserFilter()

    private var ofKind: [User] { list.items.filter { $0.kind == filter.kind } }

    /// Whoever waits for approval comes first, on an upright iPad the menu with its hint is folded away.
    var visible: [User] {
        list.items.filter(filter.matches).sorted { one, other in
            if (one.state == .pending) != (other.state == .pending) { return one.state == .pending }
            return one.displayName.isListed(before: other.displayName) ?? (one.id < other.id)
        }
    }

    /// The roles in this list, the ones the app knows first.
    var roles: [String] {
        let found = Set(ofKind.compactMap(\.role))
        return UserRole.known.filter(found.contains) + found.subtracting(UserRole.known).sorted()
    }

    func count(_ status: UserFilter.Status?) -> Int { status.map { status in ofKind.count { $0.state == status } } ?? ofKind.count }
    func count(of kind: UserFilter.Kind) -> Int { list.items.count { $0.kind == kind } }
}
