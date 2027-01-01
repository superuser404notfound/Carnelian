import NetBirdKit
import SwiftUI

/// What is open in the menu: the area with its filter, the page next to its list, and what lies on top of that.
struct MenuPlace {
    var area: Area?
    /// Stays while another area is open.
    var selection: MenuSelection?
    /// What was opened from the page of the selection, so the way back leads there.
    var path: [MenuSelection] = []
    /// The column to show where only one fits.
    var column = NavigationSplitViewColumn.sidebar
    var filter = PeerFilter()
    var userFilter = UserFilter()
    var policyFilter = PolicyFilter()
    var setupKeyFilter = SetupKeyFilter()

    init(area: Area?) { self.area = area }

    mutating func open(_ area: Area) {
        self.area = area
        filter = PeerFilter()
        userFilter = UserFilter()
        policyFilter = PolicyFilter()
        setupKeyFilter = SetupKeyFilter()
        path = []
        column = .content
    }

    mutating func open(_ page: MenuSelection) {
        selection = page
        path = []
        column = .detail
    }

    /// A page was deleted, there or in the list next to it. Goes back to what lies below it, and takes what was opened from it
    /// along. True if the page next to the list goes.
    mutating func close(deleted page: MenuSelection) -> Bool {
        if let index = path.firstIndex(of: page) { path.removeSubrange(index...) }
        guard selection == page, path.isEmpty else { return false }
        selection = nil
        return true
    }

    /// The search or the filter could hide it in the list.
    mutating func open(newSetupKey id: SetupKey.ID) {
        setupKeyFilter = SetupKeyFilter()
        open(.setupKey(id))
    }

    mutating func open(newPolicy id: Policy.ID) {
        policyFilter = PolicyFilter()
        open(.policy(id))
    }

    /// The list of the users who wait for approval, with one of them open next to it.
    mutating func openWaiting(_ id: User.ID?, in list: ModelList<User>?) {
        open(.users)
        userFilter.status = .pending
        if let id { return open(.user(id)) }
        if case .user(let old)? = selection { keepSelection(if: list.map { UserListModel(list: $0, filter: userFilter).visible.contains { $0.id == old } }) }
    }

    /// The list of the peers that have to sign in again, with one of them open next to it.
    mutating func openExpired(_ id: Peer.ID?, in list: ModelList<Peer>?) {
        open(.peers)
        filter.status = .loginExpired
        if let id { return open(.peer(id)) }
        if case .peer(let old)? = selection { keepSelection(if: list.map { PeerListModel(list: $0, filter: filter).visible.contains { $0.id == old } }) }
    }

    /// The list of the setup keys that still work, with one of them open next to it.
    mutating func openExpiring(_ id: SetupKey.ID?, in list: ModelList<SetupKey>?) {
        open(.setupKeys)
        setupKeyFilter.status = .valid
        if let id { return open(.setupKey(id)) }
        if case .setupKey(let old)? = selection { keepSelection(if: list.map { SetupKeyListModel(list: $0, filter: setupKeyFilter).visible.contains { $0.id == old } }) }
    }

    /// On an iPad somebody who is not in the list would stay open next to it.
    private mutating func keepSelection(if isListed: Bool?) {
        if isListed != true { selection = nil }
    }
}
