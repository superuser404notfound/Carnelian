import Foundation
import NetBirdKit

struct PeerFilter: Equatable {
    nonisolated enum Status: CaseIterable {
        case online, offline, loginExpired
    }

    var status: Status?
    var groupID: String?
    var text = ""

    var isEmpty: Bool { status == nil && groupID == nil && words.isEmpty }

    private var words: [Substring] { text.split(whereSeparator: \.isWhitespace) }

    /// Every word has to be somewhere in the name, an address or the DNS name.
    func matches(_ peer: Peer) -> Bool {
        if let status, !peer.has(status) { return false }
        if let groupID, peer.groups?.contains(where: { $0.id == groupID }) != true { return false }
        let places = [peer.name, peer.ip, peer.ipv6, peer.dnsLabel].compactMap(\.self) + (peer.extraDNSLabels ?? [])
        return words.allSatisfy { word in places.contains { $0.localizedStandardContains(word) } }
    }
}

/// The server allows an empty name in some places.
nonisolated private func shownName(_ name: String?, or id: String) -> String { name.flatMap { $0.isEmpty ? nil : $0 } ?? id }

extension Peer {
    /// The server also marks peers that never have to sign in again, those are fine.
    var needsLogin: Bool { isLoginExpirationEnabled == true && isLoginExpired == true }

    var displayName: String { shownName(name, or: id) }

    /// A peer whose login expired is offline as well. One with an unknown state is neither online nor offline.
    func has(_ status: PeerFilter.Status) -> Bool {
        switch status {
        case .online: isConnected == true
        case .offline: isConnected == false
        case .loginExpired: needsLogin
        }
    }
}

/// What the list of peers shows for a filter.
struct PeerListModel {
    let list: ModelList<Peer>
    var filter = PeerFilter()

    /// Peers that have to sign in again come first, on an upright iPad the menu with its hint is folded away.
    var visible: [Peer] {
        list.items.filter(filter.matches).sorted { one, other in
            if one.needsLogin != other.needsLogin { return one.needsLogin }
            return Self.isOrdered(one.displayName, other.displayName) ?? (one.id < other.id)
        }
    }

    /// The groups of these peers, so the filter needs no right to see all groups.
    var groups: [GroupReference] {
        var names: [String: GroupReference] = [:]
        for group in list.items.flatMap({ $0.groups ?? [] }) { names[group.id] = group }
        return names.values.sorted { Self.isOrdered($0.displayName, $1.displayName) ?? ($0.id < $1.id) }
    }

    func count(_ status: PeerFilter.Status?) -> Int { status.map { status in list.items.count { $0.has(status) } } ?? list.items.count }

    var skippedNote: LocalizedStringResource? {
        list.skipped == 0 ? nil : LocalizedStringResource("\(list.skipped) entries could not be read and are missing here.", comment: "Note above a list. The placeholder is the number of entries in an answer of the server that the app does not understand.")
    }

    static func isOrdered(_ one: String, _ other: String) -> Bool? {
        switch one.localizedStandardCompare(other) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: nil
        }
    }
}

extension GroupReference {
    var displayName: String { shownName(name, or: id) }
}

extension NetBirdGroup {
    var displayName: String { shownName(name, or: id) }
}

/// What this user may do with peers on this server. The rest is not shown at all.
struct PeerRights {
    let changesPeers, changesGroups, deletes: Bool
    var edits: Bool { changesPeers || changesGroups }

    init(_ session: ServerSession) {
        changesPeers = session.allows(.update, .peers)
        changesGroups = session.allows(.update, .groups) && session.allows(.read, .groups)
        deletes = session.allows(.delete, .peers)
    }
}
