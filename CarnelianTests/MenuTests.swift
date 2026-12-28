import Foundation
import NetBirdKit
import Synchronization
import Testing
@testable import Carnelian

private nonisolated func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

private func permissions(_ text: String?) throws -> Permissions {
    let user = CurrentUser(raw: try json(#"{"id":"u"\#(text.map { #","permissions":\#($0)"# } ?? "")}"#))
    return try #require(user).permissions
}

private let all = """
    {"modules":{\(["peers", "users", "groups", "policies", "setup_keys"]
        .map { #""\#($0)":{"create":true,"read":true,"update":true,"delete":true}"# }.joined(separator: ","))}}
    """

private func peers(_ entries: String...) throws -> [Peer] {
    try entries.enumerated().map { try #require(Peer(raw: try json("{\"id\":\"p\($0)\",\($1)}"))) }
}

struct AreaTests {
    private func areas(_ text: String?) throws -> [Area] { visibleAreas(for: try permissions(text)).flatMap(\.areas) }

    @Test func onlyBuiltAreasShow() throws {
        #expect(try areas(all) == [.peers])
    }

    @Test func orderFollowsTheWeb() {
        #expect(Area.allCases.starts(with: [.peers, .users, .groups, .policies]))
    }

    @Test func deniedAreaIsHidden() throws {
        #expect(try areas(#"{"modules":{"peers":{"create":true,"read":false,"update":true,"delete":true}}}"#).isEmpty)
    }

    @Test(arguments: [#"{"modules":{}}"#, "{}", #"{"modules":{"users":{"read":true}}}"#])
    func aMissingModuleIsNotPermitted(_ text: String) throws {
        #expect(try areas(text).isEmpty)
    }

    /// An older server. It may still say no to a request.
    @Test func withoutAnyPermissionsTheAreasAreReadOnly() throws {
        #expect(try areas(nil) == [.peers])
        #expect(try !permissions(nil).allows(.update, Area.peers.module))
    }

    @Test func noSectionIsEmpty() throws {
        #expect(try visibleAreas(for: permissions(all)).allSatisfy { !$0.areas.isEmpty })
    }
}

struct NeedsAttentionTests {
    @Test func expiredLoginsNeedAttention() throws {
        let items = NeedsAttention.items(peers: try peers(
            #""name":"laptop","login_expiration_enabled":true,"login_expired":true"#,
            #""name":"router","login_expiration_enabled":false,"login_expired":true"#,
            #""name":"phone","login_expiration_enabled":true,"login_expired":false"#
        ))
        #expect(items.map(\.name) == ["laptop"])
        #expect(items.map(\.peerID) == ["p0"])
    }

    @Test func nothingToDoShowsNoBlock() throws {
        #expect(NeedsAttention.items(peers: []).isEmpty)
        #expect(NeedsAttention.items(peers: try peers(#""name":"laptop""#)).isEmpty)
    }

    @Test func aPeerWithoutANameShowsItsID() throws {
        let items = NeedsAttention.items(peers: try peers(#""login_expiration_enabled":true,"login_expired":true"#))
        #expect(items.map(\.name) == ["p0"])
    }
}

struct PeerStoreTests {
    private let one = #"[{"id":"a","name":"laptop","connected":true},{"id":"b","name":"router"},{"name":"broken"}]"#

    private func store(user: String = userOne) async throws -> (PeerStore, FakeServer) {
        let (model, server) = try await app(user: user)
        return (PeerStore(session: try session(of: model)), server)
    }

    /// Two servers that are both this one, and the first is open.
    private func app(user: String = userOne) async throws -> (AppModel, FakeServer) {
        let servers = [try server("home"), try server("office")]
        let app = try TestApp(servers)
        let server = FakeServer()
        server.answer("GET /api/users/current", 200, user)
        let model = AppModel(
            servers: app.list, credentials: app.credentials, authenticator: app.authenticator,
            transport: { server.transport(for: $0, pin: nil) }, defaults: app.defaults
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
        let store = PeerStore(session: try session(of: model))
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
        await load.value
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
        let store = PeerStore(session: try session(of: model))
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
        await first.value
        #expect(store.list?.items.isEmpty == true)
    }

    /// SwiftUI cancels a pull when the view is drawn anew. That is not a lost connection.
    @Test func aCancelledCallerIsNoFailure() async throws {
        let (store, server) = try await store()
        server.answer("GET /api/peers", 200, one)
        let load = Task { await store.load() }
        load.cancel()
        await load.value
        #expect(store.problem == nil)
        #expect(store.list?.items.count == 2)
    }
}

struct SessionReadsTests {
    /// The end of the session comes after the read was asked for, but before it got its turn.
    @Test func aQueuedReadDoesNotStartAfterTheEnd() async {
        let reads = SessionReads()
        let hasStarted = Mutex(false)
        // The main actor takes them in this order, and the read itself queues up behind both.
        let answer = Task {
            await reads.run { () async throws(APIError) in hasStarted.withLock { $0 = true } }
        }
        let end = Task { reads.end() }
        await end.value
        #expect(await answer.value == nil)
        #expect(!hasStarted.withLock { $0 })
    }
}

struct BreakPointTests {
    @Test func addressesBreakAfterTheirParts() {
        let text = "https://nb.example.com:8443".withBreakPoints
        #expect(text.split(separator: "\u{200B}").map(String.init) == ["https://", "nb.", "example.", "com:", "8443"])
    }

    @Test(arguments: ["Home lab", "", "Büro 2", "St. Pauli", "end."]) func ordinaryNamesStayAsTheyAre(_ name: String) {
        #expect(name.withBreakPoints == name)
    }
}
