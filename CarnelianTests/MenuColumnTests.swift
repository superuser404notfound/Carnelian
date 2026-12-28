import SwiftUI
import Testing
@testable import Carnelian

/// Upright, the iPad mini folded the menu and the list away. "No peer selected" was all that was left.
@MainActor
struct MenuColumnTests {
    /// The list is the only column that holds the search field.
    private func isListVisible(in window: UIWindow) -> Bool {
        func fields(_ view: UIView) -> [UITextField] { [view].compactMap { $0 as? UITextField } + view.subviews.flatMap(fields) }
        return fields(window).contains { field in
            let frame = field.convert(field.bounds, to: window)
            return frame.width > 0 && window.bounds.contains(frame)
        }
    }

    @Test(.enabled { await UIDevice.current.userInterfaceIdiom == .pad }, arguments: [744, 756, 834, 1032, 1376])
    func theListIsThereInEveryWidth(_ width: CGFloat) async throws {
        let session = try await PeerScene().session
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 1000)
        window.rootViewController = UIHostingController(rootView: MenuView(session: session, openServers: {}, openSettings: {}))
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(2))
        // The first one takes longer on a simulator that has just started.
        await wait { isListVisible(in: window) }
        #expect(isListVisible(in: window))
    }
}
