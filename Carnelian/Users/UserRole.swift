import Foundation
import NetBirdKit

/// The roles as the server writes them.
enum UserRole {
    static let owner = "owner"
    private static let admin = "admin", user = "user"
    /// Billing Admin belongs to NetBird Cloud, and the two roles for the Agent Network come later. Somebody can have them all the same.
    static let known = [owner, admin, "network_admin", "auditor", user]

    /// What the form shows to choose from. A role that is not offered comes first if the user has it, so it can stay.
    /// `user` is nil for a new one.
    static func offered(for user: User?, isServiceUser: Bool, me: User?) -> [String] {
        let isOwnerOffered = user != nil && !isServiceUser && me?.role == owner
        let offered = known.filter { $0 != owner || isOwnerOffered }
        guard let role = user?.role, !offered.contains(role) else { return offered }
        return [role] + offered
    }

    /// Whether this change can take something away from the user.
    static func isLower(_ new: String, than old: String?) -> Bool {
        guard new != old, new != owner else { return false }
        return old == owner || old == admin || new == user
    }

    static func title(_ role: String) -> LocalizedStringResource {
        switch role {
        case owner: LocalizedStringResource("Owner", comment: "Role of a NetBird user, as in the dashboard. Do not translate.")
        case admin: LocalizedStringResource("Admin", comment: "Role of a NetBird user, as in the dashboard. Do not translate.")
        case "network_admin": LocalizedStringResource("Network Admin", comment: "Role of a NetBird user, as in the dashboard. Do not translate.")
        case "auditor": LocalizedStringResource("Auditor", comment: "Role of a NetBird user, as in the dashboard. Do not translate.")
        // "User" alone is the label of the user a peer belongs to, and that one is translated.
        case user: LocalizedStringResource("Role User", defaultValue: "User", comment: "Role of a NetBird user, as in the dashboard. Do not translate.")
        default: .finished(role.withBreakPoints)
        }
    }
}

/// What the user of the app may do with this user. The rest is not shown at all.
struct UserRights {
    /// Opens the form. It has the auto-assigned groups, and the role only with `changesRole`.
    let edits: Bool
    let changesRole: Bool
    /// Also unblocks.
    let blocks: Bool
    /// Approves whoever waits. Rejecting is a deletion and needs that right.
    let decides, rejects: Bool
    let deletes: Bool
    /// The server wants the right to make users for a repeated invitation, too.
    let invites: Bool
    /// Of the own access tokens and those of service users. The server lets nobody at those of other people.
    let readsTokens, createsTokens, deletesTokens: Bool

    /// What the permissions call them.
    static let tokens = "pats"

    /// `me` is the own entry in the latest list, because a role can change while the session lasts. Without it nothing is
    /// offered that must not hit the user of the app.
    init(_ user: User, me: User?, session: ServerSession) {
        let isWaiting = user.isPending == true
        let isOther = me.map { $0.id != user.id } ?? false
        let isOwner = user.role == UserRole.owner
        let mayUpdate = session.allows(.update, .users), mayDelete = session.allows(.delete, .users)

        edits = mayUpdate && !isWaiting && user.isEditable
        changesRole = edits && isOther && (!isOwner || me?.role == UserRole.owner)
        // Like the dashboard, not for service users.
        blocks = edits && isOther && !isOwner && user.isServiceUser != true
        decides = mayUpdate && isWaiting
        rejects = mayDelete && isWaiting
        deletes = mayDelete && !isWaiting && isOther && !isOwner
        invites = session.allows(.create, .users) && !isWaiting
        let ownsTokens = me?.id == user.id || user.isServiceUser == true && ["owner", "admin"].contains(me?.role)
        readsTokens = !isWaiting && ownsTokens && session.allows(.read, module: Self.tokens)
        // The form needs the list, to find a token whose answer got lost.
        createsTokens = readsTokens && session.allows(.create, module: Self.tokens)
        deletesTokens = readsTokens && session.allows(.delete, module: Self.tokens)
    }
}
