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

    /// The bar is the one that is wider than the window.
    private func bar(in view: UIView) -> UIScrollView? {
        if let found = view as? UIScrollView, found.contentSize.width > found.bounds.width, found.bounds.width > 0 { return found }
        return view.subviews.lazy.compactMap { bar(in: $0) }.first
    }

    private func model() throws -> PeerListModel { PeerListModel(list: try ModelList(raw: json(#"[{"id":"a"}]"#))) }

    private func show(_ view: some View) async throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(500))
        return window
    }

    private func open(_ choice: Choice) async throws -> (UIWindow, UIScrollView) {
        let window = try await show(Host(choice: choice, model: try model()))
        return (window, try #require(bar(in: window)))
    }

    @Test func theBarOpensAtTheChosenFilter() async throws {
        var offsets: [CGFloat] = []
        for status in [nil, PeerFilter.Status.online, .offline, .loginExpired] {
            let choice = Choice()
            choice.filter.status = status
            let (window, bar) = try await open(choice)
            offsets.append(bar.contentOffset.x)
            window.isHidden = true
        }
        #expect(offsets[0] <= 0)
        #expect(offsets == offsets.sorted() && Set(offsets).count == 4, "\(offsets)")
    }

    @Test func theBarFollowsTheChoice() async throws {
        let choice = Choice()
        let (window, bar) = try await open(choice)
        defer { window.isHidden = true }
        choice.filter.status = .loginExpired
        try await Task.sleep(for: .seconds(1))
        #expect(bar.contentOffset.x > 300)
        choice.filter.status = nil
        try await Task.sleep(for: .seconds(1))
        #expect(bar.contentOffset.x <= 0)
    }

    /// The menu can open a peer and set the filter of the list behind it, which nobody has seen yet.
    @Test func theBarOfAListBehindAPeerOpensAtTheChosenFilter() async throws {
        let choice = Choice()
        let peers = PeerStore(session: try await PeerScene().session)
        let window = try await show(Columns(choice: choice, peers: peers).environment(\.horizontalSizeClass, .compact))
        defer { window.isHidden = true }
        await peers.load()
        try await Task.sleep(for: .seconds(1))
        choice.filter.status = .loginExpired
        choice.column = .detail
        try await Task.sleep(for: .seconds(1.5))
        choice.column = .content
        // Longer than a second and a half on a busy Mac.
        await wait { (bar(in: window)?.contentOffset.x ?? 0) > 300 }
        #expect(try #require(bar(in: window)).contentOffset.x > 300)
    }
}
