import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Carnelian

@MainActor
struct ConfirmChangeTests {
    /// Stands for the screen's state that holds the warning.
    final class Screen {
        var warning: ChangeWarning?
        var performed = 0

        var item: Binding<ChangeWarning?> {
            Binding(get: { self.warning }, set: { self.warning = $0 })
        }

        func ask() -> ChangeWarning {
            let new = ChangeWarning(
                title: "Delete peer?", consequence: "Gone.", selfLockout: nil, actionTitle: "Delete",
                perform: { self.performed += 1 }
            )
            warning = new
            return new
        }

        func sheet() throws -> ChangeSheet {
            ChangeSheet(warning: try #require(warning), item: item)
        }
    }

    @Test func theActionRunsOnceAfterADoubleTap() async throws {
        let screen = Screen()
        _ = screen.ask()
        let sheet = try screen.sheet()

        let first = sheet.confirm()
        #expect(sheet.isRunning)
        #expect(sheet.confirm() == nil)
        await first?.value

        #expect(screen.performed == 1)
        #expect(screen.warning == nil)
        // The sheet is still on screen while it slides away.
        #expect(sheet.confirm() == nil)
    }

    @Test func onlyOneOfTwoAnswersRuns() async throws {
        let screen = Screen()
        var others = 0
        var warning = screen.ask()
        warning.alternative = .init(title: "Only here") { others += 1 }
        screen.warning = warning
        let sheet = try screen.sheet()

        let other = sheet.confirmAlternative()
        #expect(sheet.confirm() == nil)
        await other?.value
        #expect(sheet.confirmAlternative() == nil)
        #expect(others == 1)
        #expect(screen.performed == 0)
        #expect(screen.warning == nil)
    }

    @Test func nothingRunsAfterCancel() async throws {
        let screen = Screen()
        let warning = screen.ask()
        let sheet = try screen.sheet()

        sheet.cancel()
        await sheet.confirm()?.value
        screen.warning = warning
        await sheet.confirm()?.value

        #expect(screen.performed == 0)
    }

    @Test func nothingRunsAfterASwipeDown() async throws {
        let screen = Screen()
        let warning = screen.ask()
        let sheet = try screen.sheet()

        // What SwiftUI does with the binding of the sheet.
        screen.item.dismissingChanges.wrappedValue = nil
        #expect(screen.warning == nil)
        screen.warning = warning
        await sheet.confirm()?.value

        #expect(screen.performed == 0)
    }

    @Test func nothingRunsWhileTheSheetIsLeaving() async throws {
        let screen = Screen()
        _ = screen.ask()
        let sheet = try screen.sheet()

        sheet.isLeaving = true
        await sheet.confirm()?.value
        #expect(screen.performed == 0)

        // A swipe that was let go again.
        sheet.isLeaving = false
        await sheet.confirm()?.value
        #expect(screen.performed == 1)
    }

    @Test func nothingRunsOnceTheWarningWasClearedOrReplaced() async throws {
        let screen = Screen()
        _ = screen.ask()
        let sheet = try screen.sheet()

        screen.warning = nil
        await sheet.confirm()?.value
        _ = screen.ask()
        await sheet.confirm()?.value

        #expect(screen.performed == 0)
    }

    @Test func twoSheetsForOneWarningRunItOnce() async throws {
        let screen = Screen()
        _ = screen.ask()
        let before = try screen.sheet()
        let rebuilt = try screen.sheet()

        let first = before.confirm()
        #expect(rebuilt.isRunning)
        #expect(rebuilt.confirm() == nil)
        await first?.value

        #expect(screen.performed == 1)
    }

    @Test func aNewWarningStartsFresh() async throws {
        let screen = Screen()
        _ = screen.ask()
        await (try screen.sheet()).confirm()?.value
        _ = screen.ask()
        await (try screen.sheet()).confirm()?.value

        #expect(screen.performed == 2)
    }

    /// The wiring to UIKit: a sheet that is on its way out takes no more taps.
    @Test func aDismissedSheetStopsActingBeforeItIsGone() async throws {
        let screen = Screen()
        _ = screen.ask()
        let sheet = try screen.sheet()
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let presented = UIHostingController(rootView: ConfirmChangeSheet(sheet: sheet))
        await withCheckedContinuation { done in root.present(presented, animated: true) { done.resume() } }
        try await Task.sleep(for: .seconds(1))
        #expect(!sheet.isLeaving)

        root.dismiss(animated: true)
        // UIKit starts the transition a moment later. The limit is below the time the animation takes.
        for _ in 0..<60 where !sheet.isLeaving { try await Task.sleep(for: .milliseconds(5)) }

        #expect(root.presentedViewController != nil, "checked too late, the sheet is already gone")
        #expect(sheet.confirm() == nil)
        #expect(screen.performed == 0)
    }
}
