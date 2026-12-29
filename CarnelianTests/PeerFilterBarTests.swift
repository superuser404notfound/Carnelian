import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

/// With large text one filter fills the screen, so a chosen one that is off it could not be seen.
@MainActor
struct PeerFilterBarTests {
    @Observable final class Choice {
        var filter = PeerFilter()
        var column = NavigationSplitViewColumn.sidebar
    }

    private struct Host: View {
        @Bindable var choice: Choice
        let model: PeerListModel

        var body: some View { PeerFilterBar(model: model, filter: $choice.filter).dynamicTypeSize(.accessibility5) }
    }

    /// The columns of MenuView, where only one fits.
    private struct Columns: View {
        @Bindable var choice: Choice
        let peers: PeerStore

        var body: some View {
            NavigationSplitView(preferredCompactColumn: $choice.column) {
                Text(verbatim: "menu")
            } content: {
                PeersView(peers: peers, filter: $choice.filter, selected: nil, isCovered: choice.column != .content) { _ in }
            } detail: {
                Text(verbatim: "peer")
            }
            .dynamicTypeSize(.accessibility5)
        }
    }

    /// Usually over in a fraction of a second. On a busy Mac it can take several.
    private static let patience = Duration.seconds(30)

    /// The bar is the one that is wider than the window. How far it is scrolled, or nil while there is none.
    private func offset(in window: UIWindow) -> CGFloat? {
        scrollView(in: window) { $0.contentSize.width > $0.bounds.width && $0.bounds.width > 0 }?.contentOffset.x
    }

    private func open(_ choice: Choice) async throws -> UIWindow {
        let model = PeerListModel(list: try ModelList(raw: json(#"[{"id":"a"}]"#)))
        let window = try show(Host(choice: choice, model: model))
        await wait(atMost: Self.patience) { offset(in: window) != nil }
        return window
    }

    @Test func theBarOpensAtTheChosenFilter() async throws {
        // Looked at last, so it had as much time to move as the others.
        let unfiltered = try await open(Choice())
        defer { unfiltered.isHidden = true }
        var last: CGFloat = 0
        for status in PeerFilter.Status.allCases {
            let choice = Choice()
            choice.filter.status = status
            let window = try await open(choice)
            defer { window.isHidden = true }
            let end = ContinuousClock.now + Self.patience
            // The first offset that is further right can be one on the way.
            var seen: CGFloat?
            var next = last
            while next <= last || next != seen {
                try #require(ContinuousClock.now < end)
                seen = next
                try await Task.sleep(for: .milliseconds(100))
                next = offset(in: window) ?? 0
            }
            last = next
        }
        #expect(try #require(offset(in: unfiltered)) <= 0)
    }

    /// One bar for each way. SwiftUI drops a scroll that is asked for while another one is still moving.
    @Test func theBarFollowsTheChoice() async throws {
        let choices = [Choice(), Choice()]
        choices[1].filter.status = .loginExpired
        let windows = [try await open(choices[0]), try await open(choices[1])]
        defer { windows.forEach { $0.isHidden = true } }
        await wait(atMost: Self.patience) { offset(in: windows[1]) ?? 0 > 300 }
        choices[0].filter.status = .loginExpired
        choices[1].filter.status = nil
        await wait(atMost: Self.patience) { offset(in: windows[0]) ?? 0 > 300 }
        await wait(atMost: Self.patience) { offset(in: windows[1]) ?? 1 <= 0 }
    }

    /// The menu can open a peer and set the filter of the list behind it, which nobody has seen yet.
    @Test func theBarOfAListBehindAPeerOpensAtTheChosenFilter() async throws {
        let choice = Choice()
        let peers = PeerStore(session: try await PeerScene().session)
        let window = try show(Columns(choice: choice, peers: peers).environment(\.horizontalSizeClass, .compact))
        defer { window.isHidden = true }
        await peers.load()
        await wait(atMost: Self.patience) { isStill(window, pages: 1) }
        choice.filter.status = .loginExpired
        choice.column = .detail
        // Menu, list and peer. If the way back began earlier, the list might never have been covered.
        await wait(atMost: Self.patience) { isStill(window, pages: 3) }
        choice.column = .content
        await wait(atMost: Self.patience) { offset(in: window) ?? 0 > 300 }
    }

    /// The columns are pages of a navigation controller where only one fits. It is not on its way to another page.
    private func isStill(_ window: UIWindow, pages: Int) -> Bool {
        func all(_ controller: UIViewController) -> [UIViewController] { [controller] + controller.children.flatMap(all) }
        let navigation = window.rootViewController.map(all)?.compactMap { $0 as? UINavigationController }.first
        return navigation?.viewControllers.count == pages && navigation?.transitionCoordinator == nil
    }
}
