import Foundation
import LocalAuthentication
import NetBirdKit
import Security
import Testing
@testable import Carnelian

// MARK: The lock

@Suite(.timeLimit(.minutes(1)))
struct AppLockTests {
    private final class Clock {
        var now = ContinuousClock.now
    }

    private let clock = Clock()
    private let authenticator = FakeAuthenticator()

    private func lock(_ delay: LockDelay = .oneMinute) -> AppLock {
        AppLock(delay: delay, authenticator: authenticator, now: { [clock] in clock.now })
    }

    private func unlocked(_ delay: LockDelay = .oneMinute) async -> AppLock {
        let lock = lock(delay)
        await lock.unlock()
        #expect(lock.state == .unlocked)
        return lock
    }

    private func trip(_ lock: AppLock, _ duration: Duration) {
        lock.didEnterBackground()
        clock.now += duration
        lock.willEnterForeground()
    }

    @Test func startsLocked() {
        #expect(lock().state == .locked)
        #expect(lock().openContext == nil)
    }

    @Test func shortTripStaysOpen() async {
        let lock = await unlocked()
        trip(lock, .seconds(59))
        #expect(lock.state == .unlocked)
    }

    @Test func longTripLocks() async {
        let lock = await unlocked()
        trip(lock, .seconds(60))
        #expect(lock.state == .locked)
    }

    @Test func shortTripsDoNotAddUp() async {
        let lock = await unlocked()
        for _ in 0..<3 {
            trip(lock, .seconds(59))
            clock.now += .seconds(59)
        }
        #expect(lock.state == .unlocked)
    }

    @Test func fiveMinutesAreFiveMinutes() async {
        let lock = await unlocked(.fiveMinutes)
        trip(lock, .seconds(299))
        #expect(lock.state == .unlocked)
        trip(lock, .seconds(300))
        #expect(lock.state == .locked)
    }

    /// Before the app comes back, so the login does not wait in memory for that.
    @Test func atOnceLocksAtOnce() async {
        let lock = await unlocked(.atOnce)
        lock.didEnterBackground()
        #expect(lock.state == .locked)
        #expect(lock.openContext == nil)
    }

    @Test func secondBackgroundNoticeDoesNotRestartTheTime() async {
        let lock = await unlocked()
        lock.didEnterBackground()
        clock.now += .seconds(40)
        lock.didEnterBackground()
        clock.now += .seconds(20)
        lock.willEnterForeground()
        #expect(lock.state == .locked)
    }

    @Test func returningTwiceChangesNothing() async {
        let lock = await unlocked()
        trip(lock, .seconds(10))
        clock.now += .seconds(600)
        lock.willEnterForeground()
        #expect(lock.state == .unlocked)
    }

    @Test func oneContextFromTheUnlockToTheLock() async throws {
        let lock = await unlocked()
        let context = try #require(lock.openContext)
        #expect(authenticator.contexts.count == 1)
        #expect(authenticator.contexts.first === context)
        #expect(!isInvalidated(context))

        lock.lock()
        #expect(lock.openContext == nil)
        #expect(isInvalidated(context))

        await lock.unlock()
        #expect(lock.openContext != nil)
        #expect(lock.openContext !== context)
    }

    @Test func noContextWhileThePromptIsOpen() async {
        authenticator.gate.close()
        let lock = lock()
        let unlock = Task { await lock.unlock() }
        await authenticator.gate.waitForArrival()
        #expect(lock.state == .unlocking)
        #expect(lock.openContext == nil)
        authenticator.gate.open()
        await unlock.value
        #expect(lock.openContext != nil)
    }

    @Test func twoUnlocksAskOnce() async {
        authenticator.gate.close()
        let lock = lock()
        let unlock = Task { await lock.unlock() }
        await authenticator.gate.waitForArrival()
        await lock.unlock()
        authenticator.gate.open()
        await unlock.value
        await lock.unlock()
        #expect(authenticator.contexts.count == 1)
        #expect(lock.state == .unlocked)
    }

    @Test func faceIDAfterTheLockOpensNothing() async throws {
        authenticator.gate.close()
        let lock = lock()
        let unlock = Task { await lock.unlock() }
        await authenticator.gate.waitForArrival()
        trip(lock, .seconds(60))
        #expect(lock.state == .locked)
        #expect(isInvalidated(try #require(authenticator.contexts.first)))
        authenticator.gate.open()
        await unlock.value
        #expect(lock.state == .locked)
        #expect(lock.openContext == nil)
    }

    @Test(arguments: [
        (AuthenticationOutcome.cancelled, UnlockProblem?.none),
        (.noPasscode, .noPasscode),
        (.failed, .notRecognized),
    ])
    func refusedStaysLockedAndSaysWhy(outcome: AuthenticationOutcome, problem: UnlockProblem?) async throws {
        authenticator.outcome = outcome
        let lock = lock()
        await lock.unlock()
        #expect(lock.state == .locked)
        #expect(lock.problem == problem)
        #expect(lock.openContext == nil)
        #expect(isInvalidated(try #require(authenticator.contexts.first)))

        authenticator.outcome = .success
        await lock.unlock()
        #expect(lock.state == .unlocked)
        #expect(lock.problem == nil)
    }

    @Test func asksByItselfOnlyOnce() async {
        authenticator.outcome = .cancelled
        let lock = lock()
        await lock.unlockByItself()
        #expect(authenticator.contexts.count == 1)
        await lock.unlockByItself()
        lock.lock()
        await lock.unlockByItself()
        #expect(authenticator.contexts.count == 1)
        await lock.unlock()
        #expect(authenticator.contexts.count == 2)
    }

    @Test func asksByItselfAgainAfterATripToTheBackground() async {
        authenticator.outcome = .cancelled
        let lock = lock()
        await lock.unlockByItself()
        lock.didEnterBackground()
        await lock.unlockByItself()
        #expect(authenticator.contexts.count == 1)
        lock.willEnterForeground()
        await lock.unlockByItself()
        #expect(authenticator.contexts.count == 2)
    }

    @Test func aShortTripDoesNotAllowAnotherPromptByItself() async {
        let lock = await unlocked()
        trip(lock, .seconds(10))
        lock.lock()
        await lock.unlockByItself()
        #expect(authenticator.contexts.count == 1)
        #expect(lock.state == .locked)
    }

    @Test func everyLockIsReported() async {
        let lock = await unlocked()
        var reports = 0
        lock.onLock = { reports += 1 }
        trip(lock, .seconds(60))
        #expect(reports == 1)
    }
}

@Suite struct LockDelayTests {
    private func stored(_ app: TestApp) -> LockDelay { LockDelayStore(keychain: app.keychain).read() }

    @Test func isRememberedAndDefaultsToAMinute() throws {
        let app = try TestApp()
        #expect(stored(app) == .oneMinute)
        for delay in LockDelay.allCases {
            try app.model.setLockDelay(delay)
            #expect(stored(app) == delay)
            #expect(app.makeModel().lockDelay == delay)
        }
        let item = try #require(app.keychain.items.first { ($0[kSecAttrService as String] as? String)?.hasSuffix("lock-delay") == true })
        #expect(item[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    /// The settings go with the app, the keychain stays.
    @Test func itSurvivesAReinstall() throws {
        let app = try TestApp()
        try app.model.setLockDelay(.atOnce)
        app.defaults.removePersistentDomain(forName: app.suite)
        #expect(app.makeModel().lockDelay == .atOnce)
    }

    @Test(arguments: ["7", "-1", "soon", ""]) func unknownCountsAsAtOnce(_ value: String) throws {
        let app = try TestApp()
        try app.model.setLockDelay(.fiveMinutes)
        app.keychain.replaceData(with: Data(value.utf8), account: "delay")
        #expect(stored(app) == .atOnce)
        #expect(app.makeModel().lockDelay == .atOnce)
    }

    @Test func unreadableCountsAsAtOnce() async throws {
        let app = try TestApp([server("home")], delay: .fiveMinutes)
        await app.model.unlock()
        app.model.didEnterBackground()
        app.breakKeychain()
        app.model.decideLock()
        #expect(app.model.phase.text == "locked")
        #expect(app.model.lockDelay == .atOnce)
        app.keychain.work()
        #expect(app.makeModel().lockDelay == .fiveMinutes)
    }

    @Test func whatIsNotStoredDoesNotCount() throws {
        let app = try TestApp()
        #expect(app.model.lockDelay == .oneMinute)
        app.breakKeychain()
        #expect(throws: CertificatePinError.self) { try app.model.setLockDelay(.fiveMinutes) }
        #expect(app.model.lockDelay == .oneMinute)
    }

    @Test func aNewDelayCountsAtOnce() async throws {
        let app = try TestApp([server("home")])
        await app.model.unlock()
        try app.model.setLockDelay(.fiveMinutes)
        app.goAway(for: .seconds(299))
        #expect(app.model.phase.text == "ready home user-one")
        try app.model.setLockDelay(.atOnce)
        app.model.didEnterBackground()
        #expect(app.model.phase.text == "locked")
    }

    @Test func theDelayIsReadAgainOnTheReturn() async throws {
        let app = try TestApp([server("home")], delay: .fiveMinutes)
        await app.model.unlock()
        app.model.didEnterBackground()
        try LockDelayStore(keychain: app.keychain).write(.oneMinute)
        app.wait(.seconds(60))
        app.model.decideLock()
        #expect(app.model.phase.text == "locked")
        #expect(app.model.lockDelay == .oneMinute)
    }
}

// MARK: The phases

@Suite(.timeLimit(.minutes(1)))
struct AppModelTests {
    @Test func anEmptyListNeedsNoFaceID() async throws {
        let app = try TestApp()
        #expect(app.model.phase.text == "noServer")
        await app.model.unlock()
        await app.model.unlockByItself()
        app.goAway(for: .seconds(600))
        #expect(app.model.phase.text == "noServer")
        #expect(app.authenticator.contexts.isEmpty)
    }

    @Test func aListedServerStartsLocked() async throws {
        let app = try TestApp(signedOut: [server("home")])
        #expect(app.model.phase.text == "locked")
        #expect(app.credentials.loads.isEmpty)
        #expect(app.transport.hosts.isEmpty)
    }

    @Test func unlockConnects() async throws {
        let app = try TestApp([server("home")])
        await app.model.unlock()
        #expect(app.model.phase.text == "ready home user-one")
        #expect(app.transport.hosts == ["home.example.com"])
    }

    @Test func lockDropsSessionAndCredential() async throws {
        let app = try TestApp([server("home")])
        await app.model.unlock()
        #expect(app.model.phase.text == "ready home user-one")

        app.model.lock()
        #expect(app.model.phase.text == "locked")
        #expect(isInvalidated(try #require(app.authenticator.contexts.first)))
        #expect(!holdsSession(app.model))
    }

    /// The client holds the transport and the login together. Once the transport is gone, nobody has that client any more,
    /// also not in a closure or a task, where `holdsSession` cannot look.
    @Test func lockLeavesNobodyWithTheLogin() async throws {
        nonisolated final class Marked: HTTPTransport {
            let inner: FakeTransport
            init(_ inner: FakeTransport) { self.inner = inner }
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await inner.send(request) }
        }
        let app = try TestApp([server("home")])
        weak var transport: Marked?
        let model = AppModel(
            servers: app.list, credentials: app.credentials, authenticator: app.authenticator,
            transport: { [inner = app.transport] _ in
                let new = Marked(inner)
                transport = new
                return new
            },
            defaults: app.defaults, keychain: app.keychain, changes: app.changes
        )
        await model.unlock()
        #expect(model.phase.text == "ready home user-one")
        #expect(transport != nil)
        model.lock()
        await wait { transport == nil }
        #expect(transport == nil)
    }

    /// Looks through everything the model stores, because a copy outside of `phase` would be missed.
    private func holdsSession(_ value: Any, depth: Int = 0) -> Bool {
        if value is ServerSession || value is APIClient || value is StoredLogin || value is Credential { return true }
        guard depth < 6 else { return false }
        return Mirror(reflecting: value).children.contains { holdsSession($0.value, depth: depth + 1) }
    }

    @Test func theSearchForASessionFindsOne() async throws {
        let app = try TestApp([server("home")])
        await app.model.unlock()
        #expect(holdsSession(app.model))
    }

    @Test func longTripLocksTheSession() async throws {
        let app = try TestApp([server("home")])
        await app.model.unlock()
        app.goAway(for: .seconds(59))
        #expect(app.model.phase.text == "ready home user-one")
        app.goAway(for: .seconds(60))
        #expect(app.model.phase.text == "locked")
    }

    @Test func cancelledFaceIDKeepsTheLogin() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        app.authenticator.outcome = .cancelled
        await app.model.unlock()
        #expect(app.model.phase.text == "locked")
        #expect(app.credentials.deleteCount == 0)
        #expect(app.credentials.loads.isEmpty)

        app.authenticator.outcome = .success
        await app.model.unlock()
        #expect(app.model.phase.text == "ready home user-one")
    }

    @Test func noPasscodeIsSaid() async throws {
        let app = try TestApp([server("home")])
        app.authenticator.outcome = .noPasscode
        await app.model.unlock()
        #expect(app.model.phase.text == "locked")
        #expect(app.model.unlockProblem == .noPasscode)
    }

    @Test func syncedServerIsNotContactedUntilOpened() async throws {
        let app = try TestApp(signedOut: [server("synced")])
        await app.model.unlock()
        #expect(app.model.phase.text == "signedOut synced")
        #expect(app.transport.hosts.isEmpty)
    }

    @Test(arguments: [
        (401, "failed home unauthorized"), (403, "failed home forbidden"), (500, "failed home serverFailure(status: 500)"),
        (200, "failed home unexpectedResponse"),
    ])
    func aRefusalKeepsTheLogin(status: Int, expected: String) async throws {
        let app = try TestApp([server("home")])
        app.transport.answer(status)
        await app.model.unlock()
        #expect(app.model.phase.text == expected)
        #expect(app.credentials.deleteCount == 0)
        #expect(app.credentials.saveCount == 0)

        app.transport.answer(200, #"{"id":"user-one"}"#)
        await app.model.select(try #require(app.list.servers.first))
        #expect(app.model.phase.text == "ready home user-one")
        #expect(app.authenticator.contexts.count == 1)
    }

    @Test func switchingServersAsksOnce() async throws {
        let (home, work, lab) = (try server("home"), try server("work"), try server("lab"))
        let app = try TestApp([home, work, lab])
        await app.model.select(home)
        await app.model.unlock()
        await app.model.select(work)
        await app.model.select(lab)
        #expect(app.model.phase.text == "ready lab user-one")
        #expect(app.transport.hosts == ["home.example.com", "work.example.com", "lab.example.com"])
        #expect(app.authenticator.contexts.count == 1)
        let context = ObjectIdentifier(try #require(app.authenticator.contexts.first))
        #expect(app.credentials.loads == [context, context, context])
    }

    @Test func theSelectionIsRememberedByIDOnly() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.unlock()
        await app.model.select(work)

        let next = app.makeModel()
        await next.unlock()
        #expect(next.phase.text == "ready work user-one")
        let settings = "\(app.defaults.persistentDomain(forName: app.suite) ?? [:])"
        #expect(settings.contains(work.id.uuidString))
        #expect(!settings.contains("example.com"))
    }

    @Test func severalServersAreTheUsersChoice() async throws {
        let app = try TestApp()
        try app.arrives(server("home"))
        try app.arrives(server("work"))
        #expect(app.model.phase.text == "locked")
        await app.model.unlock()
        #expect(app.model.phase.text == "chooseServer")
        #expect(app.credentials.loads.isEmpty)
        app.goAway(for: .seconds(1))
        #expect(app.model.phase.text == "chooseServer")

        await app.model.select(try #require(app.list.servers.last))
        #expect(app.model.phase.text == "signedOut work")
        app.model.lock()
        await app.model.unlock()
        #expect(app.model.phase.text == "signedOut work")
    }

    @Test func aRememberedServerThatIsGoneIsNotReplaced() async throws {
        let (home, work, lab) = (try server("home"), try server("work"), try server("lab"))
        let app = try TestApp([home, work, lab])
        await app.model.select(lab)
        try app.list.remove(lab, everywhere: false)
        let next = app.makeModel()
        await next.unlock()
        #expect(next.phase.text == "chooseServer")
    }

    @Test func theOnlyServerIsRememberedOnceOpened() async throws {
        let work = try server("work")
        let app = try TestApp([work])
        await app.model.unlock()
        #expect(app.model.phase.text == "ready work user-one")
        try app.arrives(server("attic"))
        app.goAway(for: .seconds(1))
        #expect(app.list.servers.map(\.name) == ["attic", "work"])
        #expect(app.model.phase.text == "ready work user-one")
        #expect(app.transport.hosts == ["work.example.com"])
        let next = app.makeModel()
        await next.unlock()
        #expect(next.phase.text == "ready work user-one")
    }

    /// It was never opened, so with a second one the choice is the user's.
    @Test func theOnlyServerIsNotRememberedUnopened() async throws {
        let app = try TestApp([server("work")])
        #expect(app.model.phase.text == "locked")
        try app.arrives(server("attic"))
        app.goAway(for: .seconds(1))
        await app.model.unlock()
        #expect(app.model.phase.text == "chooseServer")
    }

    @Test func aMergedServerStaysOpen() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(work)
        await app.model.unlock()
        let twin = try app.twinArrives(of: work)
        app.goAway(for: .seconds(1))
        #expect(app.list.servers.map(\.id) == [home.id, twin.id])
        guard case .ready(let session) = app.model.phase else {
            Issue.record("Not connected: \(app.model.phase.text)")
            return
        }
        #expect(session.server == twin)
        #expect(app.transport.hosts == ["work.example.com"])

        let next = app.makeModel()
        await next.unlock()
        #expect(next.phase.text == "ready work user-one")
    }

    @Test(arguments: [true, false]) func aMergeWhileLockedKeepsTheChoice(openedBefore: Bool) async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(work)
        if openedBefore {
            await app.model.unlock()
            app.model.lock()
        }
        _ = try app.twinArrives(of: work)
        app.goAway(for: .seconds(1))
        #expect(app.model.phase.text == "locked")
        await app.model.unlock()
        #expect(app.model.phase.text == "ready work user-one")
    }

    @Test func selectingWhileLockedOnlyRemembers() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(work)
        #expect(app.model.phase.text == "locked")
        #expect(app.credentials.loads.isEmpty)
        await app.model.unlock()
        #expect(app.model.phase.text == "ready work user-one")
    }

    @Test func aRecordFromBeforeAChangeIsNotUsed() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        await app.model.unlock()
        var moved = home
        moved.address = try ServerAddress(parsing: "new.example.com")
        try app.list.update(moved)
        await app.model.select(home)
        #expect(app.model.phase.text == "signedOut home")
        #expect(app.transport.hosts == ["home.example.com"])
    }

    @Test func aServerThatIsGoneChangesNothing() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(work)
        await app.model.unlock()
        await app.model.select(try server("gone"))
        #expect(app.model.phase.text == "ready work user-one")
        #expect(app.transport.hosts == ["work.example.com"])
    }

    // MARK: Late answers

    @Test func aLoginAfterTheLockIsDropped() async throws {
        let app = try TestApp([server("home")])
        app.credentials.gate.close()
        let unlock = Task { await app.model.unlock() }
        await app.credentials.gate.waitForArrival()
        #expect(app.model.phase.text == "connecting home")
        app.model.lock()
        app.credentials.gate.open()
        await unlock.value
        #expect(app.model.phase.text == "locked")
        #expect(app.transport.hosts.isEmpty)
    }

    @Test(arguments: [200, 401]) func anAnswerAfterTheLockIsDropped(status: Int) async throws {
        let app = try TestApp([server("home")])
        app.transport.answer(status, #"{"id":"user-one"}"#)
        app.transport.gate.close()
        let unlock = Task { await app.model.unlock() }
        await app.transport.gate.waitForArrival()
        app.model.lock()
        app.transport.gate.open()
        await unlock.value
        #expect(app.model.phase.text == "locked")
    }

    @Test func anAnswerFromBeforeTheLockIsDroppedAfterTheNextUnlock() async throws {
        let app = try TestApp([server("home")])
        app.transport.answer(401)
        app.transport.gate.close()
        let first = Task { await app.model.unlock() }
        await app.transport.gate.waitForArrival()
        app.model.lock()
        app.transport.answer(200, #"{"id":"user-one"}"#)
        let second = Task { await app.model.unlock() }
        await app.transport.gate.waitForArrival(2)
        app.transport.gate.open()
        await first.value
        await second.value
        #expect(app.model.phase.text == "ready home user-one")
    }

    @Test func anAnswerOfThePreviousServerIsDropped() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(home)
        app.transport.gate.close()
        let first = Task { await app.model.unlock() }
        await app.transport.gate.waitForArrival()
        let second = Task { await app.model.select(work) }
        await app.transport.gate.waitForArrival(2)
        #expect(app.model.phase.text == "connecting work")
        app.transport.gate.open()
        await first.value
        await second.value
        #expect(app.model.phase.text == "ready work user-one")
    }

    @Test func aLoginOfThePreviousServerIsDropped() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(home)
        app.credentials.gate.close()
        let first = Task { await app.model.unlock() }
        await app.credentials.gate.waitForArrival()
        let second = Task { await app.model.select(work) }
        await app.credentials.gate.waitForArrival(2)
        app.credentials.gate.open()
        await first.value
        await second.value
        #expect(app.model.phase.text == "ready work user-one")
        #expect(app.transport.hosts == ["work.example.com"])
    }

    /// `CredentialStoring.load` invalidates the context when its task is cancelled, which would cost the user
    /// another Face ID.
    @Test func aCancelledCallerDoesNotCloseTheContext() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        await app.model.unlock()
        app.credentials.gate.close()
        let caller = Task { await app.model.select(home) }
        await app.credentials.gate.waitForArrival(2)
        caller.cancel()
        app.credentials.gate.open()
        await caller.value
        #expect(app.model.phase.text == "ready home user-one")
    }

    // MARK: Storage

    @Test func anUnreadableListIsNotAnEmptyOne() async throws {
        let app = try TestApp([server("home")])
        app.breakKeychain()
        #expect(app.model.phase.text == "storageUnreadable")
        app.model.reload()
        await app.model.unlock()
        #expect(app.model.phase.text == "storageUnreadable")
        #expect(app.authenticator.contexts.isEmpty)

        app.keychain.work()
        app.model.reload()
        #expect(app.model.phase.text == "locked")
    }

    @Test func anEmptyListThatTurnsUnreadableIsNoLongerEmpty() throws {
        let app = try TestApp()
        #expect(app.model.phase.text == "noServer")
        app.breakKeychain()
        app.goAway(for: .seconds(1))
        #expect(app.model.phase.text == "storageUnreadable")
        app.keychain.work()
        app.goAway(for: .seconds(1))
        #expect(app.model.phase.text == "noServer")
    }

    @Test func anUnreadableListLeavesAnOpenSession() async throws {
        let app = try TestApp([server("home")])
        await app.model.unlock()
        // Not the lock delay, which would lock at once.
        app.keychain.fail { _, query in
            (query[kSecAttrService as String] as? String)?.hasSuffix("lock-delay") == true ? nil : errSecInteractionNotAllowed
        }
        app.goAway(for: .seconds(1))
        #expect(app.model.phase.text == "ready home user-one")
        app.goAway(for: .seconds(60))
        #expect(app.model.phase.text == "locked")
    }

    /// `CredentialStore` also reports `.cancelled` when the keychain refuses without having asked anybody.
    @Test(arguments: [CredentialError.failed(errSecIO), .cancelled])
    func oneUnreadableLoginLeavesTheOthers(_ failure: CredentialError) async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        app.credentials.fail(failure, for: home.address)
        await app.model.select(home)
        await app.model.unlock()
        #expect(app.model.phase.text == "loginUnreadable home")
        #expect(app.transport.hosts.isEmpty)

        await app.model.select(work)
        #expect(app.model.phase.text == "ready work user-one")
        #expect(app.authenticator.contexts.count == 1)
        #expect(app.credentials.deleteCount == 0)
        #expect(app.credentials.saveCount == 0)
    }

    @Test func retryingALoginUsesANewContext() async throws {
        let app = try TestApp([server("home")])
        app.credentials.fail(.cancelled)
        await app.model.unlock()
        app.credentials.fail(nil)
        await app.model.retryLogin()
        #expect(app.model.phase.text == "ready home user-one")
        let contexts = app.authenticator.contexts
        #expect(contexts.count == 2)
        #expect(app.credentials.loads == contexts.map { ObjectIdentifier($0) })
        #expect(contexts.map(isInvalidated) == [true, false])
        app.model.lock()
        #expect(contexts.map(isInvalidated) == [true, true])
    }

    @Test func aCancelledRetryChangesNothing() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        app.credentials.fail(.failed(errSecIO), for: home.address)
        await app.model.select(home)
        await app.model.unlock()
        app.authenticator.outcome = .cancelled
        await app.model.retryLogin()
        #expect(app.model.phase.text == "loginUnreadable home")
        #expect(app.authenticator.contexts.count == 2)
        #expect(app.authenticator.contexts.map(isInvalidated) == [false, true])
        await app.model.select(work)
        #expect(app.model.phase.text == "ready work user-one")
    }

    @Test func aLockEndsTheRetry() async throws {
        let app = try TestApp([server("home")])
        app.credentials.fail(.cancelled)
        await app.model.unlock()
        app.authenticator.gate.close()
        let retry = Task { await app.model.retryLogin() }
        await app.authenticator.gate.waitForArrival(2)
        app.model.lock()
        #expect(app.authenticator.contexts.map(isInvalidated) == [true, true])
        app.authenticator.gate.open()
        await retry.value
        #expect(app.model.phase.text == "locked")
        #expect(app.credentials.loads.count == 1)
    }

    @Test func anotherServerDuringTheRetryWins() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        app.credentials.fail(.cancelled, for: home.address)
        await app.model.select(home)
        await app.model.unlock()
        app.authenticator.gate.close()
        let retry = Task { await app.model.retryLogin() }
        await app.authenticator.gate.waitForArrival(2)
        await app.model.select(work)
        app.authenticator.gate.open()
        await retry.value
        #expect(app.model.phase.text == "ready work user-one")
        #expect(app.authenticator.contexts.map(isInvalidated) == [false, true])
    }

    @Test func aListThatWasNeverReadIsNotEmpty() async throws {
        let app = try TestApp()
        app.breakKeychain()
        #expect(app.model.phase.text == "storageUnreadable")
        app.model.serversChanged()
        #expect(app.model.phase.text == "storageUnreadable")
        await app.model.select(try server("home"))
        #expect(app.model.phase.text == "storageUnreadable")
        app.model.lock()
        #expect(app.model.phase.text == "storageUnreadable")
    }

    @Test func aDamagedSyncSwitchDoesNotHideServersSilently() throws {
        let app = try TestApp()
        try app.arrives(server("synced"))
        app.setSyncSwitch("o?")
        #expect(app.model.phase.text == "storageUnreadable")
        #expect(app.list.isSyncSwitchDamaged)
        app.model.serversChanged()
        app.model.lock()
        #expect(app.model.phase.text == "storageUnreadable")
    }

    @Test func listedServersWorkWithADamagedSyncSwitch() async throws {
        let app = try TestApp()
        app.setSyncSwitch("o?")
        let home = try app.list.add(server("home"))
        app.credentials.put(secret, for: home.address)
        await app.model.unlock()
        #expect(app.model.phase.text == "ready home user-one")
    }

    @Test(arguments: ["on", "off"]) func aReadableSyncSwitchIsNotDamaged(_ value: String) throws {
        let app = try TestApp()
        app.setSyncSwitch(value)
        #expect(app.model.phase.text == "noServer")
        #expect(!app.list.isSyncSwitchDamaged)
    }

    @Test(arguments: [
        (CertificatePinError.keychain(errSecIO), "loginUnreadable home"), (.notAFingerprint, "certificateDamaged home"),
    ])
    func anUnreadablePinStopsTheConnection(error: CertificatePinError, expected: String) async throws {
        let app = try TestApp([server("home")])
        let model = AppModel(
            servers: app.list, credentials: app.credentials, authenticator: app.authenticator,
            transport: { _ throws(CertificatePinError) in throw error }, defaults: app.defaults, keychain: app.keychain, changes: app.changes
        )
        await model.unlock()
        #expect(model.phase.text == expected)
    }

    // MARK: Changes to the list

    @Test func theFirstServerLocks() async throws {
        let app = try TestApp()
        #expect(app.model.phase.text == "noServer")
        let home = try app.list.add(server("home"))
        await app.model.select(home)
        #expect(app.model.phase.text == "locked")
        await app.model.unlockByItself()
        #expect(app.model.phase.text == "signedOut home")
    }

    @Test func removingTheOpenServerOpensTheOnlyOneLeft() async throws {
        let (home, work) = (try server("home"), try server("work"))
        let app = try TestApp([home, work])
        await app.model.select(home)
        await app.model.unlock()

        try app.list.remove(home, everywhere: false)
        app.model.serversChanged()
        #expect(app.model.phase.text == "connecting work")
        await wait { app.model.phase.text != "connecting work" }
        #expect(app.model.phase.text == "ready work user-one")

        try app.list.remove(work, everywhere: false)
        app.model.serversChanged()
        #expect(app.model.phase.text == "noServer")
        #expect(isInvalidated(try #require(app.authenticator.contexts.first)))
    }

    @Test func removingTheOpenServerWithTwoLeftAsks() async throws {
        let (home, work, lab) = (try server("home"), try server("work"), try server("lab"))
        let app = try TestApp([home, work, lab])
        await app.model.select(home)
        await app.model.unlock()

        try app.list.remove(home, everywhere: false)
        app.model.serversChanged()
        #expect(app.model.phase.text == "chooseServer")
        #expect(app.transport.hosts == ["home.example.com"])

        try app.list.remove(work, everywhere: false)
        app.model.serversChanged()
        await wait { app.model.phase.text == "ready lab user-one" }
    }

    @Test func anAnswerOfARemovedServerIsDropped() async throws {
        let (home, work, lab) = (try server("home"), try server("work"), try server("lab"))
        let app = try TestApp([home, work, lab])
        await app.model.select(home)
        app.transport.gate.close()
        let unlock = Task { await app.model.unlock() }
        await app.transport.gate.waitForArrival()
        try app.list.remove(home, everywhere: false)
        app.model.serversChanged()
        app.transport.gate.open()
        await unlock.value
        #expect(app.model.phase.text == "chooseServer")
    }

    @Test func aRenamedServerStaysConnected() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        await app.model.unlock()
        var renamed = home
        renamed.name = "cellar"
        try app.list.update(renamed)
        app.model.serversChanged()
        #expect(app.model.phase.text == "ready cellar user-one")
        #expect(app.transport.hosts.count == 1)
    }

    @Test func aRenameWhileConnectingIsKept() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        app.transport.gate.close()
        let unlock = Task { await app.model.unlock() }
        await app.transport.gate.waitForArrival()
        var renamed = home
        renamed.name = "cellar"
        try app.list.update(renamed)
        app.model.serversChanged()
        #expect(app.model.phase.text == "connecting cellar")
        app.transport.gate.open()
        await unlock.value
        #expect(app.model.phase.text == "ready cellar user-one")
    }

    @Test func aMovedServerIsNotContactedWithTheOldLogin() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        await app.model.unlock()
        var moved = home
        moved.address = try ServerAddress(parsing: "new.example.com")
        try app.list.update(moved)
        app.model.serversChanged()
        await wait { app.model.phase.text != "connecting home" }
        #expect(app.model.phase.text == "signedOut home")
        #expect(app.transport.hosts == ["home.example.com"])
    }
}
