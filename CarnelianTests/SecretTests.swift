import LinkPresentation
import NetBirdKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Carnelian

final class FakePasteboard: PasteboardAccess {
    private(set) var items: [[String: Any]]?
    private(set) var options: [UIPasteboard.OptionsKey: Any] = [:]

    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) { (self.items, self.options) = (items, options) }
}

private let link = Secret("https://nb.example.com/invite?token=nbi_made-up")

/// The part of the page with the share sheet. It goes with the secret, like on the page.
@Observable private final class Sharing {
    let secret: ShownSecret
    var isRequested = false
    var warning: ChangeWarning?
    /// The user is done with the secret, and something else stands in its place.
    var isDone = false

    init(_ secret: ShownSecret) { self.secret = secret }

    func lock() { secret.appDidLock() }

    func openSheet(on page: UIViewController) async throws -> UIActivityViewController {
        isRequested = true
        // The first one after the start of a simulator takes long.
        await wait(atMost: .seconds(20)) { page.presentedViewController.map { $0.viewIfLoaded?.window != nil && !$0.isBeingPresented } ?? false }
        return try #require(page.presentedViewController as? UIActivityViewController)
    }
}

private extension UIWindow {
    /// Everything that moves in it stops where it is, until `startClock()`.
    func stopClock() {
        layer.timeOffset = layer.convertTime(CACurrentMediaTime(), from: nil)
        layer.speed = 0
    }

    func startClock() {
        (layer.speed, layer.timeOffset) = (1, 0)
    }
}

/// Brings a page in and never gets done with it, until `finish()`.
private final class EndlessTransition: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    private(set) var context: (any UIViewControllerContextTransitioning)?

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? { self }
    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { 0.3 }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        if let view = context.view(forKey: .to) { context.containerView.addSubview(view) }
        self.context = context
    }

    func finish() {
        context?.completeTransition(true)
        context = nil
    }
}

private struct SharingHost: View {
    @Bindable var state: Sharing

    var body: some View {
        ZStack {
            Color.white
            if state.secret.text != nil, !state.isDone { ShareSheet(secret: state.secret, isRequested: $state.isRequested, isAsking: state.warning != nil) }
        }
        .confirmChange(item: $state.warning)
    }
}

/// A session of somebody who may make users, but not everything else.
func session(update: Bool, delete: Bool) async throws -> ServerSession {
    let all = #""users":{"create":true,"read":true,"update":true,"delete":true}"#
    #expect(userWithAllRights.contains(all))
    return try await PeerScene(user: userWithAllRights.replacing(all, with: #""users":{"create":true,"read":true,"update":\#(update),"delete":\#(delete)}"#)).session
}

@Suite(.timeLimit(.minutes(1)))
struct SecretTests {
    private func shown() -> ShownSecret { ShownSecret(link, kind: .inviteLink(email: "kim@example.com", expiresAt: nil)) }

    @Test(arguments: [true, false]) func aSecretGoesWithTheLock(_ byLocking: Bool) async throws {
        let scene = try await PeerScene()
        let secret = shown()
        try scene.session.reads.watch(secret)
        let shared = SharedSecret(secret)
        #expect(secret.text == link.text)
        // Every way out of a session, not only the lock.
        if byLocking { scene.model.lock() } else { try scene.session.reads.end() }
        #expect(secret.text == nil)
        let sheet = UIActivityViewController(activityItems: [], applicationActivities: nil)
        #expect(shared.activityViewController(sheet, itemForActivityType: nil) == nil)
        #expect(secret.closeWarning {} == nil)
        #expect(secret.shareWarning {} == nil)
        let pasteboard = FakePasteboard()
        secret.copy(to: pasteboard)
        #expect(pasteboard.items == nil)
        #expect(!secret.wasTaken)
    }

    @Test func aSecretAfterTheEndIsEmptyFromTheStart() async throws {
        let scene = try await PeerScene()
        let reads = try scene.session.reads
        scene.model.lock()
        let secret = shown()
        reads.watch(secret)
        #expect(secret.text == nil)
    }

    @Test func aCopiedSecretStaysOnThisDevice() throws {
        let pasteboard = FakePasteboard()
        let now = Date(timeIntervalSince1970: 1_000)
        SecretClipboard.copy(link.text, to: pasteboard, now: now)
        #expect(pasteboard.items?.count == 1)
        #expect(pasteboard.items?.first?[UTType.utf8PlainText.identifier] as? String == link.text)
        #expect(pasteboard.options[.localOnly] as? Bool == true)
        #expect(pasteboard.options[.expirationDate] as? Date == now.addingTimeInterval(60))
        #expect(pasteboard.options.count == 2)
    }

    /// With a real pasteboard, but one that belongs only to this test.
    @Test func clearingLeavesNothing() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        SecretClipboard.copy(link.text, to: pasteboard)
        #expect(pasteboard.string == link.text)
        SecretClipboard.clear(pasteboard)
        #expect(pasteboard.numberOfItems == 0)
    }

    @Test func doneAsksIfNothingWasTaken() async throws {
        let secret = shown()
        var closes = 0
        let question = try #require(secret.closeWarning { closes += 1 })
        #expect(text(question.consequence).hasPrefix("You have neither copied nor shared it"))
        await question.perform()
        #expect(closes == 1)

        // Only looking at the share sheet takes nothing.
        secret.shared(isCompleted: false)
        #expect(secret.closeWarning {} != nil)
        secret.shared(isCompleted: true)
        #expect(secret.closeWarning {} == nil)

        let other = shown()
        other.copy(to: FakePasteboard())
        #expect(other.wasTaken)
        #expect(other.closeWarning {} == nil)
    }

    /// After a minute the clipboard is empty, and the page has the only one again.
    @Test func aCopyCountsOnlyWhileItIsInTheClipboard() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let secret = ShownSecret(link, kind: .inviteLink(email: "kim@example.com", expiresAt: nil)) { now }
        let pasteboard = FakePasteboard()
        secret.copy(to: pasteboard)
        #expect(pasteboard.options[.expirationDate] as? Date == now.addingTimeInterval(60))
        now += 59
        #expect(secret.closeWarning {} == nil)
        now += 1
        #expect(!secret.wasTaken)
        let question = secret.closeWarning {}
        #expect(question.map { text($0.consequence).hasPrefix("The copy is no longer in the clipboard, and you have not shared it.") } == true)
        // Copied once more, the minute starts again.
        secret.copy(to: pasteboard)
        #expect(secret.wasTaken)
        now += 60
        secret.shared(isCompleted: true)
        now += 600
        #expect(secret.wasTaken)
    }

    /// Each kind has its own right, so one of them alone must not change the other advice.
    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)]) func theAdviceFollowsTheRights(_ update: Bool, _ delete: Bool) async throws {
        let session = try await session(update: update, delete: delete)
        let link = shown(), password = ShownSecret(Secret("made-up"), kind: .password(email: "kim@example.com"))
        let renew = update ? "If you need a link later, renew the invite." : "If you need a link later, somebody who may change users has to renew the invite."
        let again = delete ? "If it gets lost, delete the user, then create the user again."
            : "If it gets lost, somebody who may delete users has to delete this user. After that you can create the user again."
        for (secret, advice) in [(link, renew), (password, again)] {
            let wayBack = secret.kind.wayBack(in: session)
            #expect(text(wayBack) == advice)
            #expect(text(ShownSecret.Kind.once(wayBack: wayBack)).hasSuffix("\n\n" + advice))
            #expect(text(try #require(secret.closeWarning(wayBack: wayBack) {}).consequence).hasSuffix("\n\n" + advice))
        }
    }

    /// A token has none.
    @Test func withoutAdviceThereIsNoEmptyParagraph() throws {
        #expect(text(ShownSecret.Kind.once(wayBack: nil)).hasSuffix("when the app locks."))
        #expect(text(try #require(shown().closeWarning {}).consequence).hasSuffix("cannot show it again."))
    }

    // MARK: The share sheet and the lock

    /// iOS says "not completed" for a cancelled activity, too, and leaves the share sheet open.
    @Test func aCancelledActivityDoesNotStopTheLock() async throws {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), sheet = try await state.openSheet(on: page)
        sheet.completionWithItemsHandler?(.mail, false, nil, nil)
        #expect(!state.secret.wasTaken)
        #expect(page.presentedViewController === sheet)
        let composer = UIViewController()
        await withCheckedContinuation { done in sheet.present(composer, animated: false) { done.resume() } }
        state.lock()
        await wait { page.presentedViewController == nil && composer.view.window == nil }
        #expect(page.presentedViewController == nil)
        #expect(composer.view.window == nil)
    }

    @Test func sharingWorksAgainAfterACancelledActivity() async throws {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), first = try await state.openSheet(on: page)
        first.completionWithItemsHandler?(.mail, false, nil, nil)
        await withCheckedContinuation { done in first.dismiss(animated: false) { done.resume() } }
        // Not a word from iOS about that, and still it neither comes back by itself nor stays away for good.
        #expect(!state.isRequested)
        try await Task.sleep(for: .milliseconds(200))
        #expect(page.presentedViewController == nil)
        let second = try await state.openSheet(on: page)
        #expect(second !== first)
        state.lock()
        await wait { page.presentedViewController == nil }
        #expect(page.presentedViewController == nil)
    }

    /// iOS takes a moment to bring the sheet in, and nobody presents it until then.
    @Test func aLockBeforeTheSheetComesInClosesItToo() async throws {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController)
        state.isRequested = true
        await wait { !state.isRequested }
        #expect(page.presentedViewController == nil, "looked too late, it is there already")
        state.lock()
        try await Task.sleep(for: .seconds(2))
        #expect(page.presentedViewController == nil)
    }

    /// A lock does not wait for an animation. The clock of the window keeps running: with a stopped one, the animation sometimes
    /// never ended on an iPad, and no page closes before that.
    @Test(arguments: [0, 100, 300], [false, true]) func aLockWhileSomethingIsComingInClosesIt(_ milliseconds: Int, _ isComposer: Bool) async throws {
        // A busy Mac can get to the lock too late, and that round says nothing.
        let most = 5
        for _ in 0..<most {
            if try await locksInTime(after: .milliseconds(milliseconds), isComposer) { return }
        }
        Issue.record("The page was in already, \(most) times")
    }

    /// False if the page was in before the lock.
    private func locksInTime(after pause: Duration, _ isComposer: Bool) async throws -> Bool {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController)
        let coming: UIViewController
        if isComposer {
            let sheet = try await state.openSheet(on: page)
            coming = UIViewController()
            sheet.present(coming, animated: true)
        } else {
            state.isRequested = true
            await wait(atMost: .seconds(20)) { page.presentedViewController != nil }
            coming = try #require(page.presentedViewController)
        }
        await wait(atMost: .seconds(20)) { coming.viewIfLoaded?.window != nil }
        try await Task.sleep(for: pause)
        let isInTime = coming.isBeingPresented
        state.lock()
        // UIKit lets it come in first and takes it away then, which needs a second and on a busy Mac more.
        await wait(atMost: .seconds(10)) { page.presentedViewController == nil }
        // Longer than the animation, so it also sees one that comes back.
        try await Task.sleep(for: .seconds(1))
        #expect(page.presentedViewController == nil)
        #expect(coming.viewIfLoaded?.window == nil)
        return isInTime
    }

    /// The clock of the window stands still and stays so, which holds a page on its way in for good. UIKit drops every
    /// dismissal until a page is in, so asking again is not enough.
    @Test(arguments: [false, true]) func aLockClosesAPageThatIsStuckOnItsWayIn(_ isComposer: Bool) async throws {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer {
            window.startClock()
            window.isHidden = true
        }
        let page = try #require(window.rootViewController)
        let coming: UIViewController
        if isComposer {
            let sheet = try await state.openSheet(on: page)
            window.stopClock()
            coming = UIViewController()
            sheet.present(coming, animated: true)
        } else {
            window.stopClock()
            state.isRequested = true
            await wait(atMost: .seconds(20)) { page.presentedViewController != nil }
            coming = try #require(page.presentedViewController)
        }
        await wait(atMost: .seconds(20)) { coming.viewIfLoaded?.window != nil }
        #expect(coming.isBeingPresented)
        state.lock()
        await wait(atMost: .seconds(10)) { page.presentedViewController == nil && coming.viewIfLoaded?.window == nil }
        #expect(page.presentedViewController == nil)
        #expect(coming.viewIfLoaded?.window == nil)
    }

    /// A mail whose way in does not depend on a clock, so nothing ends it from outside. It goes as soon as it is in, however
    /// many looks that takes.
    @Test func aLockWaitsForAPageThatTakesLongToComeIn() async throws {
        let window = try show(Color.white)
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), sheet = UIViewController(), composer = UIViewController()
        let secret = shown(), coordinator = ShareSheet.Coordinator(secret, pause: .milliseconds(20)), transition = EndlessTransition()
        coordinator.present(sheet, from: page)
        await wait { sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented }
        composer.modalPresentationStyle = .custom
        composer.transitioningDelegate = transition
        sheet.present(composer, animated: true)
        await wait { transition.context != nil }
        secret.appDidLock()
        coordinator.close()
        // Far more than 25 looks, which is where a lock used to stop looking.
        try await Task.sleep(for: .seconds(2))
        #expect(composer.isBeingPresented)
        transition.finish()
        await wait { page.presentedViewController == nil }
        #expect(page.presentedViewController == nil)
        #expect(composer.viewIfLoaded?.window == nil)
    }

    /// What lies on top of the page is stopped. The page itself goes on, also if the one on top never goes.
    @Test func aLockStopsOnlyWhatIsOnThePage() async throws {
        let window = try show(Color.white)
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), sheet = UIViewController(), composer = UIViewController(), other = UIView()
        let secret = shown(), coordinator = ShareSheet.Coordinator(secret, pause: .milliseconds(20)), transition = EndlessTransition()
        page.view.addSubview(other)
        coordinator.present(sheet, from: page)
        await wait(atMost: .seconds(20)) { sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented }
        composer.modalPresentationStyle = .custom
        composer.transitioningDelegate = transition
        sheet.present(composer, animated: true)
        await wait { transition.context != nil }
        let all: [UIView] = [page.view, other, sheet.view, composer.view]
        for view in all {
            let blinking = CABasicAnimation(keyPath: "opacity")
            (blinking.fromValue, blinking.duration, blinking.repeatCount) = (0.5, 1, .infinity)
            view.layer.add(blinking, forKey: "test")
        }
        secret.appDidLock()
        await wait { composer.view.layer.animation(forKey: "test") == nil }
        #expect(composer.isBeingPresented)
        #expect(all.map { $0.layer.animation(forKey: "test") != nil } == [true, true, false, false])
        transition.finish()
        await wait { page.presentedViewController == nil }
        #expect(page.presentedViewController == nil)
    }

    /// The sheet hears of the lock itself. It does not depend on SwiftUI taking its view away.
    @Test func aLockClosesTheSheetWithoutItsView() async throws {
        let window = try show(Color.white)
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), sheet = UIViewController()
        let secret = shown(), coordinator = ShareSheet.Coordinator(secret)
        coordinator.present(sheet, from: page)
        await wait { sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented }
        secret.appDidLock()
        await wait { page.presentedViewController == nil }
        #expect(page.presentedViewController == nil)
        #expect(coordinator.isClosed)
    }

    /// The share sheet has made room for a mail, and the lock comes before the mail does.
    @Test func aComposerThatComesInAfterTheLockGoesToo() async throws {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), composer = UIViewController()
        let sheet = try await state.openSheet(on: page)
        await withCheckedContinuation { done in sheet.dismiss(animated: false) { done.resume() } }
        state.lock()
        // The view has gone, and its last look found nothing.
        await wait { page.children.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(page.presentedViewController == nil)
        await withCheckedContinuation { done in page.present(composer, animated: false) { done.resume() } }
        await wait { page.presentedViewController == nil }
        #expect(page.presentedViewController == nil)
        #expect(composer.viewIfLoaded?.window == nil)
    }

    /// The list of invites stands in the same sheet as the link before it, and asks its own questions.
    @Test func whatOpensAfterDoneStays() async throws {
        let state = Sharing(shown()), window = try show(SharingHost(state: state))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), question = UIViewController()
        let sheet = try await state.openSheet(on: page)
        await withCheckedContinuation { done in sheet.dismiss(animated: false) { done.resume() } }
        state.isDone = true
        await wait { page.children.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        await withCheckedContinuation { done in page.present(question, animated: false) { done.resume() } }
        try await Task.sleep(for: .seconds(2))
        #expect(page.presentedViewController === question)
    }

    /// Whoever unlocks right away and opens something keeps it.
    @Test func aPageOfTheNextSessionStays() async throws {
        let state = Sharing(shown()), window = try show(PageHost(state: state))
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController), next = UIViewController()
        await wait(atMost: .seconds(20)) { root.presentedViewController.map { $0.viewIfLoaded?.window != nil && !$0.isBeingPresented } ?? false }
        let page = try #require(root.presentedViewController)
        _ = try await state.openSheet(on: page)
        state.lock()
        await wait(atMost: .seconds(10)) { page.presentedViewController == nil }
        await withCheckedContinuation { done in root.dismiss(animated: false) { done.resume() } }
        await withCheckedContinuation { done in root.present(next, animated: false) { done.resume() } }
        try await Task.sleep(for: .seconds(2))
        #expect(root.presentedViewController === next)
    }

    private struct PageHost: View {
        let state: Sharing
        @State private var isOpen = true

        var body: some View {
            Color.white.sheet(isPresented: $isOpen) { SharingHost(state: state).interactiveDismissDisabled() }
        }
    }

    /// What a tap beside a sheet asks before it closes it. Private, so only the tests look there.
    private func closesByTap(_ page: UIViewController) throws -> Bool {
        let controller = try #require(page.presentationController), question = NSSelectorFromString("_shouldDismiss")
        let answer = try #require(controller.method(for: question))
        try #require(controller.responds(to: question))
        return unsafeBitCast(answer, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(controller, question)
    }

    /// With something on top, UIKit does not ask the page whether it may close, but what is below it. On an iPad a tap beside
    /// the share sheet can get through to that.
    @Test func aTapBesideTheShareSheetDoesNotCloseThePage() async throws {
        let secret = shown(), window = try show(PageHost(state: Sharing(secret)))
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController)
        await wait(atMost: .seconds(20)) { root.presentedViewController.map { $0.viewIfLoaded?.window != nil && !$0.isBeingPresented } ?? false }
        let page = try #require(root.presentedViewController), sheet = UIViewController(), coordinator = ShareSheet.Coordinator(secret)
        #expect(try !closesByTap(page))
        coordinator.present(sheet, from: page)
        await wait(atMost: .seconds(20)) { sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented }
        #expect(try !closesByTap(page))
        // Other sheets close by a tap again afterwards.
        coordinator.close()
        #expect(!root.isModalInPresentation)
    }

    /// The question before sharing or closing lies on top of the page, too.
    @Test func aTapBesideAQuestionDoesNotCloseThePage() async throws {
        let state = Sharing(shown()), window = try show(PageHost(state: state))
        defer { window.isHidden = true }
        let root = try #require(window.rootViewController)
        await wait(atMost: .seconds(20)) { root.presentedViewController.map { $0.viewIfLoaded?.window != nil && !$0.isBeingPresented } ?? false }
        let page = try #require(root.presentedViewController)
        state.warning = state.secret.closeWarning {}
        await wait(atMost: .seconds(20)) { page.presentedViewController.map { $0.viewIfLoaded?.window != nil && !$0.isBeingPresented } ?? false }
        #expect(page.presentedViewController != nil)
        #expect(try !closesByTap(page))
        state.lock()
        await wait { !root.isModalInPresentation }
        #expect(!root.isModalInPresentation)
    }

    /// Mail or Messages lie on top of the share sheet, with the secret filled in. Some take its place instead.
    @Test(arguments: [true, false]) func everythingAboveTheShareSheetGoesWithIt(_ isOnTop: Bool) async throws {
        let window = try show(Color.white)
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController), sheet = UIViewController(), composer = UIViewController()
        let coordinator = ShareSheet.Coordinator(shown())
        coordinator.present(sheet, from: page)
        await wait { sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented }
        if !isOnTop { await withCheckedContinuation { done in sheet.dismiss(animated: false) { done.resume() } } }
        await withCheckedContinuation { done in (isOnTop ? sheet : page).present(composer, animated: false) { done.resume() } }
        #expect(composer.view.window != nil)
        coordinator.close()
        await wait { page.presentedViewController == nil }
        #expect(page.presentedViewController == nil)
        #expect(composer.view.window == nil)
    }

    @Test(arguments: [ShownSecret.Kind.inviteLink(email: "kim@example.com", expiresAt: nil), .password(email: "kim@example.com")])
    func sharingSaysWhatItMeans(_ kind: ShownSecret.Kind) async throws {
        let secret = ShownSecret(Secret("made-up"), kind: kind)
        var shares = 0
        let question = try #require(secret.shareWarning { shares += 1 })
        #expect(text(question.consequence).hasPrefix("Whoever has this"))
        #expect(shares == 0)
        await question.perform()
        #expect(shares == 1)
        // The question alone gives nothing away.
        #expect(!secret.wasTaken)
    }

    @Test func aSecretHidesItself() {
        let secret = shown()
        var dump = ""
        Swift.dump(secret, to: &dump)
        #expect(!dump.contains("made-up"))
        #expect(!"\(secret)".contains("made-up"))
        #expect(!text(secret.kind.spoken).contains("made-up"))
        let sheet = UIActivityViewController(activityItems: [], applicationActivities: nil)
        #expect(SharedSecret(secret).activityViewControllerPlaceholderItem(sheet) as? String == "")
        #expect(SharedSecret(secret).activityViewControllerLinkMetadata(sheet)?.title == "Invite link")
    }
}
