import Foundation
import NetBirdKit

/// A part of NetBird with a row of its own in the menu, in the order of the web dashboard.
///
/// The titles are NetBird's own names and stay English in every language.
enum Area: CaseIterable {
    case peers, users, groups, policies, setupKeys

    var title: LocalizedStringResource {
        switch self {
        case .peers: LocalizedStringResource("Peers", comment: "NetBird term, the devices in the network. Do not translate.")
        case .users: LocalizedStringResource("Users", comment: "Menu row, as in the NetBird dashboard. Do not translate.")
        case .groups: LocalizedStringResource("Groups", comment: "Menu row, as in the NetBird dashboard. Do not translate.")
        case .policies: LocalizedStringResource("Policies", comment: "NetBird term, the access rules. Do not translate.")
        case .setupKeys: LocalizedStringResource("Setup Keys", comment: "NetBird term, keys that add devices to the network. Do not translate.")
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

    /// The others have no screen yet and stay hidden.
    var isBuilt: Bool { self == .peers || self == .users || self == .groups }
}

/// What is open next to the list of its area, by the ID the server gave it.
enum MenuSelection: Hashable {
    case peer(String), user(String), group(String)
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
        let areas = section.areas.filter { $0.isBuilt && permissions.allows(.read, $0.module) }
        return areas.isEmpty ? nil : AreaSection(id: section.id, areas: areas)
    }
}
