import NetBirdKit
import Synchronization
import Testing
@testable import Carnelian

struct RecordStoreTests {
    private let one = #"[{"id":"a","name":"laptop","connected":true},{"id":"b","name":"router"},{"name":"broken"}]"#

    private func records(_ session: ServerSession) -> RecordStore<Peer> {
        let repository = PeerRepository(client: session.client)
        return RecordStore(session: session, area: .peers) { () async throws(APIError) in try await repository.peers() }
    }

    private func store(user: String = userOne) async throws -> (RecordStore<Peer>, FakeServer) {
        let (model, server) = try await app(user: user)
        return (records(try session(of: model)), server)
    }

    /// Two servers that are both this one, and the first is open.
    private func app(user: String = userOne) async throws -> (AppModel, FakeServer) {
        let servers = [try server("home"), try server("office")]
        let app = try TestApp(servers)
        let server = FakeServer()
        server.answer("GET /api/users/current", 200, user)
        let model = AppModel(
            servers: app.list, credentials: app.credentials, authenticator: app.authenticator,
            transport: { server.transport(for: $0, pin: nil) }, defaults: app.defaults, keychain: app.keychain, changes: app.changes
        )
        await model.unlock()
        await model.select(servers[0])
        return (model, server)
    }

    private func session(of model: AppModel) throws -> ServerSession {
        guard case .ready(let session) = model.phase else { throw APIError.unexpectedResponse }
        return session
    }

    enum End: CaseIterable { case lock, otherServer, signOut, removal }

    /// Ruling 39: no read outlives the lock or the session.
    @Test(arguments: End.allCases) func theEndOfTheSessionStopsALoad(_ end: End) async throws {
        let (model, server) = try await app()
        server.answer("GET /api/peers", 200, one)
        let wasCancelled = Mutex(false)
        let store = records(try session(of: model))
        let gate = Gate()
        gate.close()
        server.hold("GET /api/peers", at: gate) { wasCancelled.withLock { $0 = true } }
        let load = Task { await store.load() }
        await gate.waitForArrival()
        let home = try #require(model.phase.server)
        switch end {
        case .lock: model.lock()
        case .otherServer: await model.select(try #require(model.servers.servers.first { $0.id != home.id }))
        case .signOut: try await model.signOut(of: home, deletingToken: false)
        case .removal: for server in model.servers.servers { try model.remove(server, everywhere: false) }
        }
        #expect(wasCancelled.withLock { $0 })
        gate.open()
        _ = await load.value
        #expect(store.list == nil)
        #expect(store.problem == nil)
        #expect(!store.isLoading)

        let before = server.lines.count { $0 == "GET /api/peers" }
        await store.load()
        #expect(server.lines.count { $0 == "GET /api/peers" } == before)
    }

    @Test func aRenameStopsNothing() async throws {
        let (model, server) = try await app()
        server.answer("GET /api/peers", 200, one)
        let store = records(try session(of: model))
        try model.rename(try #require(model.phase.server), to: "Cellar")
        await store.load()
        #expect(store.list?.items.count == 2)
    }

    /// Pulling down loads too, not only the menu.
    @Test func withoutPermissionNothingIsAsked() async throws {
        let (store, server) = try await store(user: #"{"id":"user-one","permissions":{"modules":{}}}"#)
        await store.load()
        #expect(!server.lines.contains("GET /api/peers"))
        #expect(store.problem == nil)
    }

    /// The right to see peers says nothing about groups.
    @Test func everyAreaNeedsItsOwnPermission() async throws {
        let (model, server) = try await app(user: #"{"id":"user-one","permissions":{"modules":{"peers":{"read":true}}}}"#)
        server.answer("GET /api/peers", 200, one)
        server.answer("GET /api/groups", 200, "[]")
        let session = try session(of: model)
        let repository = PeerRepository(client: session.client)
        let groups = RecordStore(session: session, area: .groups) { () async throws(APIError) in try await repository.groups() }
        #expect(await !groups.load())
        #expect(!server.lines.contains("GET /api/groups"))
        #expect(await records(session).load())
    }

    @Test func loadsTheList() async throws {
        let (store, server) = try await store()
        #expect(store.list == nil)
        server.answer("GET /api/peers", 200, one)
        await store.load()
        #expect(store.list?.items.map(\.id) == ["a", "b"])
        #expect(store.list?.skipped == 1)
        #expect(store.problem == nil)
        #expect(!store.isLoading)
    }

    @Test func aFailureKeepsTheOldList() async throws {
        let (store, server) = try await store()
        server.answer("GET /api/peers", 200, one)
        await store.load()
        server.answer("GET /api/peers", 500)
        await store.load()
        #expect(store.problem == .serverFailure(status: 500))
        #expect(store.list?.items.count == 2)
        server.answer("GET /api/peers", 200, "[]")
        await store.load()
        #expect(store.problem == nil)
        #expect(store.list?.items.isEmpty == true)
    }

    /// Pulling down starts a second load while the first is still on its way. After a change only the later one counts.
    @Test func anEarlierAnswerDoesNotReplaceALaterOne() async throws {
        let (store, server) = try await store()
        let gate = Gate()
        gate.close()
        server.answer("GET /api/peers", 200, one)
        server.hold("GET /api/peers", at: gate)
        let first = Task { await store.load() }
        await gate.waitForArrival()
        server.hold("GET /api/peers", at: Gate())
        server.answer("GET /api/peers", 200, "[]")
        await store.load()
        #expect(store.list?.items.isEmpty == true)
        gate.open()
        // The later one asked after it, so the list is new enough for the first caller, too.
        #expect(await first.value)
        #expect(store.list?.items.isEmpty == true)
    }

    /// The first answer comes back while the later one is still on its way.
    @Test(arguments: [true, false]) func anOvertakenLoadWaitsForTheLaterOne(_ arrives: Bool) async throws {
        let (store, server) = try await store()
        let (one, two) = (Gate(), Gate())
        one.close()
        two.close()
        server.answer("GET /api/peers", arrives ? 200 : 500, "[]")
        server.hold("GET /api/peers", at: one)
        let first = Task { await store.load() }
        await one.waitForArrival()
        server.hold("GET /api/peers", at: two)
        let second = Task { await store.load() }
        await two.waitForArrival()
        one.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.isLoading)
        two.open()
        #expect(await first.value == arrives)
        #expect(await second.value == arrives)
        #expect((store.list != nil) == arrives)
        // And one that comes back after everything is over.
        one.close()
        server.hold("GET /api/peers", at: one)
        let late = Task { await store.load() }
        await one.waitForArrival(2)
        server.hold("GET /api/peers", at: Gate())
        await store.load()
        one.open()
        #expect(await late.value == arrives)
    }

    /// A list that was asked for before the deletion still has the entry.
    @Test func aLateAnswerDoesNotBringADeletedEntryBack() async throws {
        let (store, server) = try await store()
        server.answer("GET /api/peers", 200, one)
        await store.load()
        let gate = Gate()
        gate.close()
        server.hold("GET /api/peers", at: gate)
        let late = Task { await store.load() }
        await gate.waitForArrival()
        store.forget("a")
        #expect(store.list?.items.map(\.id) == ["b"])
        gate.open()
        #expect(await late.value)
        #expect(store.list?.items.map(\.id) == ["b"])
        #expect(store.list?.skipped == 1)
        // A deleted user who signs in again has the same ID, so a list asked for later counts.
        await store.load()
        #expect(store.list?.items.map(\.id) == ["a", "b"])
    }

    // MARK: The list a form asks for itself

    private func fetch(_ store: RecordStore<Peer>, _ session: ServerSession) async throws(APIError) -> [String] {
        try await store.fetch { () async throws(APIError) in try await PeerRepository(client: session.client).peers() }.items.map(\.id)
    }

    @Test func aFetchedListIsTheOneOnScreen() async throws {
        let (model, server) = try await app()
        let session = try session(of: model), store = records(session)
        server.answer("GET /api/peers", 500)
        await store.load()
        await #expect(throws: APIError.serverFailure(status: 500)) { try await fetch(store, session) }
        #expect(store.list == nil && store.problem != nil && store.version == 0)
        server.answer("GET /api/peers", 200, one)
        #expect(try await fetch(store, session) == ["a", "b"])
        #expect(store.list?.items.map(\.id) == ["a", "b"] && store.problem == nil && store.version == 1)
        // A failure is the form's business.
        server.answer("GET /api/peers", 500)
        await #expect(throws: APIError.serverFailure(status: 500)) { try await fetch(store, session) }
        #expect(store.list?.items.count == 2 && store.problem == nil)
    }

    /// Whoever asked last is right, a load or a form.
    @Test(arguments: [true, false]) func aFetchedListKeepsTheOrder(_ isFetchedFirst: Bool) async throws {
        let (model, server) = try await app()
        let session = try session(of: model), store = records(session), gate = Gate()
        gate.close()
        server.answer("GET /api/peers", 200, one)
        server.hold("GET /api/peers", at: gate)
        let first = Task { isFetchedFirst ? try await fetch(store, session) == ["b"] : await store.load() }
        await gate.waitForArrival()
        server.hold("GET /api/peers", at: Gate())
        server.answer("GET /api/peers", 200, #"[{"id":"b","name":"router"}]"#)
        if isFetchedFirst { await store.load() } else { #expect(try await fetch(store, session) == ["b"]) }
        gate.open()
        #expect(try await first.value)
        #expect(store.list?.items.map(\.id) == ["b"] && store.version == 1 && !store.isLoading)
    }

    /// The load was asked for first and fails last. Its caller gets what it asked for: a list from after the call.
    @Test func aFailureThatIsOlderThanTheListSaysNothing() async throws {
        let (model, server) = try await app()
        let session = try session(of: model), store = records(session), gate = Gate()
        gate.close()
        server.answer("GET /api/peers", 500)
        server.hold("GET /api/peers", at: gate)
        let late = Task { await store.load() }
        await gate.waitForArrival()
        server.hold("GET /api/peers", at: Gate())
        server.answer("GET /api/peers", 200, one)
        #expect(try await fetch(store, session) == ["a", "b"])
        gate.open()
        #expect(await late.value)
        #expect(store.problem == nil && store.list?.items.count == 2 && store.version == 1 && !store.isLoading)
        // A later one that fails does count.
        server.answer("GET /api/peers", 500)
        #expect(await !store.load())
        #expect(store.problem == .serverFailure(status: 500))
    }

    /// A form can have sent something after its list, and then only the latest load knows what came of it.
    @Test func anOvertakenLoadDoesNotTakeAFetchedListForTheAnswer() async throws {
        let (model, server) = try await app()
        let session = try session(of: model), store = records(session), gate = Gate()
        gate.close()
        server.answer("GET /api/peers", 200, one)
        server.hold("GET /api/peers", at: gate)
        let late = Task { await store.load() }
        await gate.waitForArrival()
        server.hold("GET /api/peers", at: Gate())
        _ = try await fetch(store, session)
        server.answer("GET /api/peers", 500)
        #expect(await !store.load())
        gate.open()
        #expect(await !late.value)
        #expect(store.problem == .serverFailure(status: 500))
    }

    @Test func aFetchedListDoesNotBringADeletedEntryBack() async throws {
        let (model, server) = try await app()
        let session = try session(of: model), store = records(session), gate = Gate()
        gate.close()
        server.answer("GET /api/peers", 200, one)
        server.hold("GET /api/peers", at: gate)
        let late = Task { try await fetch(store, session) }
        await gate.waitForArrival()
        store.forget("a")
        gate.open()
        #expect(try await late.value == ["b"])
        #expect(store.list?.items.map(\.id) == ["b"])
    }

    /// The form may finish after a lock, but the store takes nothing any more.
    @Test func aFetchedListThatComesAfterALockIsNotKept() async throws {
        let (model, server) = try await app()
        let session = try session(of: model), store = records(session), gate = Gate()
        gate.close()
        server.answer("GET /api/peers", 200, one)
        server.hold("GET /api/peers", at: gate)
        let late = Task { try await fetch(store, session) }
        await gate.waitForArrival()
        model.lock()
        gate.open()
        #expect(try await late.value == ["a", "b"])
        #expect(store.list == nil && store.version == 0)
    }

    /// SwiftUI cancels a pull when the view is drawn anew. That is not a lost connection.
    @Test func aCancelledCallerIsNoFailure() async throws {
        let (store, server) = try await store()
        server.answer("GET /api/peers", 200, one)
        let load = Task { await store.load() }
        load.cancel()
        _ = await load.value
        #expect(store.problem == nil)
        #expect(store.list?.items.count == 2)
    }
}
