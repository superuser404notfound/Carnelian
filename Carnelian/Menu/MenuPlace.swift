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
    mutating func openWaiting(_ id: User.ID?) {
        open(.users)
        userFilter.status = .pending
        if let id { open(.user(id)) }
    }

    /// The list of the peers that have to sign in again, with one of them open next to it.
    mutating func openExpired(_ id: Peer.ID?) {
        open(.peers)
        filter.status = .loginExpired
        if let id { open(.peer(id)) }
    }

    /// The list of the setup keys that still work, with one of them open next to it.
    mutating func openExpiring(_ id: SetupKey.ID?) {
        open(.setupKeys)
        setupKeyFilter.status = .valid
        if let id { open(.setupKey(id)) }
    }
}
