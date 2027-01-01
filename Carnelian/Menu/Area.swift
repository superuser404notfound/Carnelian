import Foundation
import NetBirdKit

/// A part of NetBird with a row of its own in the menu, in the order of the web dashboard.
///
/// The titles are NetBird's own names and stay English in every language. They are for the menu and the lists, inside a page
/// it is `titleInPage`.
enum Area: CaseIterable {
    case peers, users, groups, policies, setupKeys

    var title: LocalizedStringResource {
        switch self {
        case .peers: LocalizedStringResource("Peers", comment: "NetBird term, the devices in the network. Do not translate.")
        case .users: LocalizedStringResource("Users", comment: "Menu row and title of its list, also next to 'Service Users' there, as in the NetBird dashboard. Do not translate.")
        case .groups: LocalizedStringResource("Groups", comment: "Menu row and title of its list, as in the NetBird dashboard. Do not translate.")
        case .policies: LocalizedStringResource("Policies", comment: "NetBird term, the access rules. Do not translate.")
        case .setupKeys: LocalizedStringResource("Setup Keys", comment: "NetBird term, keys that add devices to the network. Do not translate.")
        }
    }

    /// For a heading, a label or a choice inside a page. Groups and users are ordinary words there.
    var titleInPage: LocalizedStringResource {
        switch self {
        case .users: LocalizedStringResource("Users in a page", defaultValue: "Users", comment: "On the page of a group: label in front of the names of the users that have this group, and one entry of the list of what could not be read. 'User' is an ordinary word here, translate it. Only the menu row and the title of its list stay in English.")
        case .groups: LocalizedStringResource("Groups in a page", defaultValue: "Groups", comment: "Heading above the groups of a peer, and the choice in the form for a policy that a side is groups and not one peer. 'Group' is an ordinary word here, translate it. Only the menu row and the title of its list stay in English.")
        case .peers, .policies, .setupKeys: title
        }
    }

    var symbol: String {
        switch self {
        case .peers: "display"
        case .users: "person"
        case .groups: "square.stack.3d.up"
        case .policies: "lock"
        case .setupKeys: "key"
        }
    }

    /// The name in the server's permissions.
    var module: String {
        switch self {
        case .peers: "peers"
        case .users: "users"
        case .groups: "groups"
        case .policies: "policies"
        case .setupKeys: "setup_keys"
        }
    }
}

/// What is open next to the list of its area, by the ID the server gave it.
enum MenuSelection: Hashable {
    case peer(String), user(String), group(String), policy(String), setupKey(String)
}

struct AreaSection: Identifiable {
    enum Heading {
        case main, networking, account
    }

    let id: Heading
    let areas: [Area]

    /// The first section has none, as in the dashboard.
    var title: LocalizedStringResource? {
        switch id {
        case .main: nil
        case .networking: LocalizedStringResource("Networking", comment: "Heading in the menu, as in the NetBird dashboard. Do not translate.")
        case .account: LocalizedStringResource("Account", comment: "Heading in the menu, as in the NetBird dashboard. Do not translate.")
        }
    }
}

/// What the menu shows to this user. Sections without a row are left out.
func visibleAreas(for permissions: Permissions) -> [AreaSection] {
    [
        AreaSection(id: .main, areas: [.peers, .users, .groups]),
        AreaSection(id: .networking, areas: [.policies]),
        AreaSection(id: .account, areas: [.setupKeys]),
    ].compactMap { section in
        let areas = section.areas.filter { permissions.allows(.read, $0.module) }
        return areas.isEmpty ? nil : AreaSection(id: section.id, areas: areas)
    }
}
