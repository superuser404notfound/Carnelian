import Foundation
import NetBirdKit
import Synchronization
import Testing
@testable import Carnelian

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
        #expect(try areas(all) == [.peers, .groups])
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
        #expect(try areas(nil) == [.peers, .groups])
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
