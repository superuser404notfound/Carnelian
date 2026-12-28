import Foundation
import NetBirdKit
import Synchronization
import Testing

/// Answers in the given order, so a request too many fails the test.
private actor ScriptedTransport: HTTPTransport {
    enum Answer {
        case ok(String)
        case status(Int)
        case failure(URLError.Code)
        case refused(APIError)
    }

    private(set) var requests: [URLRequest] = []
    private var answers: [Answer]

    /// Told the number of each request while it is under way.
    private let onRequest: @Sendable (Int) -> Void

    init(_ answers: [Answer], onRequest: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.answers = answers
        self.onRequest = onRequest
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        onRequest(requests.count)
        guard !answers.isEmpty else {
            Issue.record("Unexpected \(request.httpMethod ?? "") \(request.url?.path() ?? "")")
            throw URLError(.cannotConnectToHost)
        }
        switch answers.removeFirst() {
        case .ok(let body): return (Data(body.utf8), response(request, 200))
        case .status(let status): return (Data(), response(request, status))
        case .failure(let code): throw URLError(code)
        case .refused(let error): throw error
        }
    }

    private func response(_ request: URLRequest, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    var log: [String] {
        requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }
    }

    var bodies: [JSONValue] {
        requests.compactMap(\.httpBody).compactMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}

private func repository(_ transport: ScriptedTransport, isReadOnly: Bool = false) throws -> PeerRepository {
    PeerRepository(client: APIClient(
        address: try ServerAddress(parsing: "nb.example.com"),
        credential: Credential.token("abc"),
        isReadOnly: isReadOnly,
        transport: transport
    ))
}

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func failure<T>(_ body: () async throws(APIError) -> T) async -> APIError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error
    }
}

private func peerText(_ name: String = "A", id: String = "p1", ssh: String = "false", ip: String = "100.64.0.1") -> String {
    """
    {"id":"\(id)","name":"\(name)","ip":"\(ip)","ipv6":"fd00::1","ssh_enabled":\(ssh),"login_expiration_enabled":true,
     "inactivity_expiration_enabled":true,"approval_required":false,"connected":true,"groups":[{"id":"g1"}],"x_future":7}
    """
}

private func original() throws -> Peer {
    try #require(Peer(raw: json(peerText())))
}

private func groupText(_ id: String, _ peers: [String], name: String = "lab", resources: String = "null") -> String {
    let members = peers.map { #"{"id":"\#($0)","name":"n"}"# }.joined(separator: ",")
    let count = resources == "null" ? #","resources_count":0"# : ""
    return #"{"id":"\#(id)","name":"\#(name)","issued":"api","peers_count":\#(peers.count),"peers":[\#(members)],"resources":\#(resources)\#(count),"x_future":7}"#
}

private let rename: [String: JSONValue] = ["name": .string("B")]

// MARK: - Loading and deleting

@Test func loadsPeers() async throws {
    let transport = ScriptedTransport([.ok("[\(peerText()),5]"), .ok("[\(peerText(id: "p2"))]"), .ok(peerText())])
    let peers = try repository(transport)

    let all = try await peers.peers()
    #expect(all.items.map(\.id) == ["p1"])
    #expect(all.skipped == 1)
    #expect(try await peers.accessiblePeers(id: "p1").items.map(\.id) == ["p2"])
    #expect(try await peers.peer(id: "p1").name == "A")
    #expect(await transport.log == ["GET /api/peers", "GET /api/peers/p1/accessible-peers", "GET /api/peers/p1"])
}

@Test func loadsWhatIsAroundAPeer() async throws {
    let transport = ScriptedTransport([
        .ok("[\(groupText("g1", ["p1"])),5]"), .ok(#"[{"id":"x1"}]"#),
        .ok(#"[{"id":"u1","name":"Kim"},{"id":"u2","name":"","email":"sam@example.com"},{"id":"u3"},{"name":"no id"}]"#), .ok("{}"),
    ])
    let peers = try repository(transport)

    let groups = try await peers.groups()
    #expect(groups.items.map(\.allPeerIDs) == [["p1"]])
    #expect(groups.skipped == 1)
    #expect(try await peers.policies().items.map(\.id) == ["x1"])
    #expect(try await peers.userNames() == ["u1": "Kim", "u2": "sam@example.com"])
    #expect(await failure { () throws(APIError) in try await peers.userNames() } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/groups", "GET /api/policies", "GET /api/users", "GET /api/users"])
}

@Test func aShortenedMemberListIsNotTheWholeOne() throws {
    #expect(try #require(NetBirdGroup(raw: json(#"{"id":"g1","peers":[{"id":"p1"}],"peers_count":2}"#))).allPeerIDs == nil)
    #expect(try #require(NetBirdGroup(raw: json(#"{"id":"g1","peers":null,"peers_count":0}"#))).allPeerIDs == [])
}

@Test func aPeerWithMissingFieldsIsNotEditable() throws {
    #expect(try original().isEditable)
    #expect(try #require(Peer(raw: json(#"{"id":"p1","name":"A","ssh_enabled":true}"#))).isEditable == false)
}

@Test func aListWithoutSomeEntriesKeepsTheCountOfTheUnreadable() throws {
    let list = try ModelList<Peer>(raw: json(#"[{"id":"a"},{"id":"b"},5]"#)).without(["a", "z"])
    #expect(list.items.map(\.id) == ["b"])
    #expect(list.skipped == 1)
}

@Test func answerAboutAnotherPeerIsRefused() async throws {
    let transport = ScriptedTransport([.ok(peerText(id: "p2")), .ok(peerText(id: "p2"))])
    let peers = try repository(transport)
    let original = try original()

    #expect(await failure { () throws(APIError) in try await peers.peer(id: "p1") } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in try await peers.save(original, edits: rename, overwrite: true) } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/peers/p1", "GET /api/peers/p1"])
}

@Test func deletesOnePeer() async throws {
    let transport = ScriptedTransport([.ok("{}")])
    try await repository(transport).delete(id: "p?1")
    #expect(await transport.log == ["DELETE /api/peers/p%3F1"])
}

@Test(arguments: ["", "..", "../groups/g1", "a/b"])
func idThatIsNoIDReachesNothing(_ id: String) async throws {
    let transport = ScriptedTransport([])
    let peers = try repository(transport)
    #expect(await failure { () throws(APIError) in try await peers.delete(id: id) } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in try await peers.peer(id: id) } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in try await peers.accessiblePeers(id: id) } == .unexpectedResponse)
}

// MARK: - Saving

@Test func saveLoadsFirst() async throws {
    let transport = ScriptedTransport([.ok(peerText()), .ok(peerText("B"))])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: false)

    guard case .saved(let peer) = outcome else { Issue.record("\(outcome)"); return }
    #expect(peer.name == "B")
    #expect(await transport.log == ["GET /api/peers/p1", "PUT /api/peers/p1"])
}

@Test func addressIsSentOnlyWhenEdited() async throws {
    let transport = ScriptedTransport([.ok(peerText(ssh: "true")), .ok(peerText("B"))])
    _ = try await repository(transport).save(original(), edits: rename, overwrite: false)

    // The whole body: every other writable field from the fresh object, no address, no approval_required.
    #expect(await transport.bodies == [try json("""
    {"name":"B","ssh_enabled":true,"login_expiration_enabled":true,"inactivity_expiration_enabled":true,"x_future":7}
    """)])
}

@Test func addressIsSentWhenEdited() async throws {
    let transport = ScriptedTransport([.ok(peerText()), .ok(peerText(ip: "100.64.0.9"))])
    _ = try await repository(transport).save(original(), edits: ["ip": .string("100.64.0.9")], overwrite: false)

    let body = try #require(await transport.bodies.first)
    #expect(body["ip"] == .string("100.64.0.9"))
    #expect(body["ipv6"] == nil)
    #expect(body["name"] == .string("A"))
}

@Test func addressEditedBackIsNotSent() async throws {
    let transport = ScriptedTransport([.ok(peerText(ip: "100.64.0.5")), .ok(peerText("B"))])
    let edits = rename.merging(["ip": .string("100.64.0.1")]) { $1 }
    _ = try await repository(transport).save(original(), edits: edits, overwrite: true)

    let body = try #require(await transport.bodies.first)
    #expect(body["ip"] == nil)
    #expect(body["name"] == .string("B"))
}

@Test func conflictSendsNothing() async throws {
    let transport = ScriptedTransport([.ok(peerText("C"))])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: false)

    guard case .conflict(let fields) = outcome else { Issue.record("\(outcome)"); return }
    #expect(fields == [FieldConflict(field: "name", mine: .string("B"), theirs: .string("C"))])
    #expect(await transport.log == ["GET /api/peers/p1"])
}

@Test func overwriteStillBuildsOnTheFreshObject() async throws {
    let transport = ScriptedTransport([.ok(peerText("C", ssh: "true")), .ok(peerText("B", ssh: "true"))])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: true)

    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    let body = try #require(await transport.bodies.first)
    #expect(body["name"] == .string("B"))
    #expect(body["ssh_enabled"] == .bool(true))
}

@Test(arguments: [[:], ["name": .string("A")], ["ssh_enabled": .bool(true)]] as [[String: JSONValue]])
func nothingToChangeIsNotWritten(_ edits: [String: JSONValue]) async throws {
    let transport = ScriptedTransport([.ok(peerText(ssh: "true"))])
    let outcome = try await repository(transport).save(original(), edits: edits, overwrite: false)

    guard case .saved(let peer) = outcome else { Issue.record("\(outcome)"); return }
    #expect(peer.isSSHEnabled == true)
    #expect(await transport.log == ["GET /api/peers/p1"])
}

@Test(arguments: ["approval_required", "groups", "id", "connected", "x_future"])
func editOfAnythingElseIsRefused(_ field: String) async throws {
    let transport = ScriptedTransport([])
    let peers = try repository(transport)
    let original = try original()
    #expect(await failure { () throws(APIError) in
        try await peers.save(original, edits: [field: .bool(true)], overwrite: true)
    } == .unexpectedResponse)
}

@Test(arguments: [("name", .null), ("ssh_enabled", .string("true")), ("ssh_enabled", .null), ("ip", .null), ("ipv6", .bool(false))] as [(String, JSONValue)])
func editOfTheWrongTypeIsRefused(_ field: String, _ value: JSONValue) async throws {
    // The server reads null as false for a switch.
    let transport = ScriptedTransport([])
    let peers = try repository(transport)
    let original = try original()
    #expect(await failure { () throws(APIError) in
        try await peers.save(original, edits: [field: value], overwrite: true)
    } == .unexpectedResponse)
}

@Test(arguments: ["name", "ssh_enabled", "login_expiration_enabled", "inactivity_expiration_enabled"], [nil, JSONValue.null])
func incompletePeerIsNotWritten(_ field: String, _ value: JSONValue?) async throws {
    guard case .object(var fields) = try json(peerText()) else { return }
    fields[field] = value
    let text = String(decoding: try JSONEncoder().encode(JSONValue.object(fields)), as: UTF8.self)
    let transport = ScriptedTransport([.ok(text)])
    let peers = try repository(transport)
    let original = try original()

    #expect(await failure { () throws(APIError) in
        try await peers.save(original, edits: ["name": .string("B"), "ssh_enabled": .bool(true)], overwrite: true)
    } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/peers/p1"])
}

@Test func lostConnectionReloads() async throws {
    let transport = ScriptedTransport([.ok(peerText()), .failure(.timedOut), .ok(peerText("B"))])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: false)

    guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
    #expect(current?.name == "B")
    #expect(await transport.log == ["GET /api/peers/p1", "PUT /api/peers/p1", "GET /api/peers/p1"])
}

@Test func lostConnectionWithoutReloadKnowsNothing() async throws {
    let transport = ScriptedTransport([.ok(peerText()), .failure(.timedOut), .failure(.timedOut)])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: false)

    guard case .outcomeUnknown(current: nil) = outcome else { Issue.record("\(outcome)"); return }
}

@Test(arguments: ["", "{}", #"{"id":"p2"}"#])
func acceptedWithoutThePeerIsUnknown(_ answer: String) async throws {
    let transport = ScriptedTransport([.ok(peerText()), .ok(answer), .ok(peerText("B"))])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: false)

    guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
    #expect(current?.name == "B")
}

@Test func rejectedSaveIsNotRepeated() async throws {
    let transport = ScriptedTransport([.ok(peerText()), .status(500)])
    let outcome = try await repository(transport).save(original(), edits: rename, overwrite: false)
    guard case .refused(.serverFailure(status: 500)) = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.requests.count == 2)
}

/// Before the change was sent, or turned away at the door.
@Test(arguments: [([502], APIError.serverFailure(status: 502)), ([200, 403], .forbidden)])
func anErrorMeansThatNothingWasChanged(_ answers: [Int], _ error: APIError) async throws {
    let transport = ScriptedTransport(answers.map { $0 == 200 ? .ok(peerText()) : .status($0) })
    let (peers, original) = (try repository(transport), try original())
    #expect(await failure { () throws(APIError) in try await peers.save(original, edits: rename, overwrite: false) } == error)
}

/// NetBird saves an address before it looks at the rest, so any refusal of a change with one leaves a doubt.
@Test(arguments: ["ip", "ipv6"], [
    (401, APIError.unauthorized), (403, .forbidden), (404, .notFound), (405, .unsupportedByServer), (307, .redirectRefused),
    (422, .rejected(message: "")), (500, .serverFailure(status: 500)),
])
func aRefusedAddressMayBeSaved(_ field: String, _ refusal: (status: Int, error: APIError)) async throws {
    let transport = ScriptedTransport([.ok(peerText()), .status(refusal.status)])
    let edits = [field: JSONValue.string(field == "ip" ? "100.64.0.9" : "fd00::9")]
    let outcome = try await repository(transport).save(original(), edits: edits, overwrite: false)
    guard case .refused(refusal.error) = outcome else { Issue.record("\(outcome)"); return }
}

@Test(arguments: [APIError.unreachable, .certificateRejected, .certificateChanged(old: "AA", new: "BB")])
func anAddressThatWasNeverSentIsNotSaved(_ error: APIError) async throws {
    let transport = ScriptedTransport([.ok(peerText()), .refused(error)])
    let (peers, original) = (try repository(transport), try original())
    #expect(await failure { () throws(APIError) in
        try await peers.save(original, edits: ["ip": .string("100.64.0.9")], overwrite: false)
    } == error)
}

// MARK: - Deadline

/// Passes the deadline while the given request is under way, like an app that iOS stops and continues hours later.
private func interrupted(_ answers: [ScriptedTransport.Answer], at request: Int) throws -> (ScriptedTransport, PeerRepository) {
    let hours = Mutex(0)
    let start = ContinuousClock.now
    let transport = ScriptedTransport(answers) { if $0 == request { hours.withLock { $0 = 5 } } }
    let deadline = WriteDeadline(start + .seconds(45)) { start + .seconds(3600 * hours.withLock { $0 }) }
    return (transport, try repository(transport).limited(by: deadline))
}

@Test func aLateGroupStepIsNotSent() async throws {
    let (transport, peers) = try interrupted([.ok(groupText("g1", [])), .ok(groupText("g1", ["p1"]))], at: 2)
    #expect(try await peers.setGroups(peerID: "p1", from: ["g0"], to: ["g1", "g2"])
        == GroupChangeResult(changed: ["g1"], failed: ["g2", "g0"], stoppedBy: .deadlinePassed))
    #expect(await transport.log == ["GET /api/groups/g1", "PUT /api/groups/g1"])
}

@Test func aGroupLoadedInTimeIsNotWrittenTooLate() async throws {
    let (transport, peers) = try interrupted([.ok(groupText("g1", []))], at: 1)
    #expect(try await peers.setGroups(peerID: "p1", from: [], to: ["g1"])
        == GroupChangeResult(changed: [], failed: ["g1"], stoppedBy: .deadlinePassed))
    #expect(await transport.log == ["GET /api/groups/g1"])
}

@Test func aGroupChangeThatWasSentIsNeverCalledFailed() async throws {
    let (transport, peers) = try interrupted([.ok(groupText("g1", [])), .failure(.networkConnectionLost)], at: 2)
    #expect(try await peers.setGroups(peerID: "p1", from: [], to: ["g1", "g2"])
        == GroupChangeResult(changed: [], failed: ["g2"], unknown: ["g1"], stoppedBy: .deadlinePassed))
    #expect(await transport.requests.count == 2)
}

@Test func aPeerLoadedInTimeIsNotWrittenTooLate() async throws {
    let (transport, peers) = try interrupted([.ok(peerText())], at: 1)
    let original = try original()
    #expect(await failure { () throws(APIError) in try await peers.save(original, edits: rename, overwrite: false) } == .deadlinePassed)
    #expect(await transport.log == ["GET /api/peers/p1"])
}

@Test func aSaveThatWasSentIsUnknownNotFailed() async throws {
    let (transport, peers) = try interrupted([.ok(peerText()), .failure(.networkConnectionLost)], at: 2)
    let outcome = try await peers.save(original(), edits: rename, overwrite: false)
    guard case .outcomeUnknown(current: nil) = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.requests.count == 2)
}

@Test func readOnlyModeSendsNothing() async throws {
    let transport = ScriptedTransport([])
    let peers = try repository(transport, isReadOnly: true)
    let original = try original()

    #expect(await failure { () throws(APIError) in try await peers.save(original, edits: rename, overwrite: false) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await peers.save(original, edits: [:], overwrite: false) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await peers.setGroups(peerID: "p1", from: [], to: ["g1"]) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await peers.setGroups(peerID: "p1", from: [], to: []) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await peers.delete(id: "p1") } == .readOnly)
}

// MARK: - Groups of a peer

@Test func setGroupsUsesTheFreshMemberList() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["p1", "p2"])), .ok(groupText("g1", ["p1", "p2", "p3"]))])
    let result = try await repository(transport).setGroups(peerID: "p3", from: [], to: ["g1"])

    #expect(result == GroupChangeResult(changed: ["g1"], failed: []))
    #expect(await transport.log == ["GET /api/groups/g1", "PUT /api/groups/g1"])
    #expect(await transport.bodies == [try json(#"{"name":"lab","peers":["p1","p2","p3"],"resources":[],"x_future":7}"#)])
}

@Test func leavingAGroupKeepsTheOthers() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["p1", "p2", "p3"])), .ok(groupText("g1", ["p1", "p3"]))])
    let result = try await repository(transport).setGroups(peerID: "p2", from: ["g1"], to: [])

    #expect(result == GroupChangeResult(changed: ["g1"], failed: []))
    #expect(await transport.bodies.first?["peers"] == .array([.string("p1"), .string("p3")]))
}

@Test func setGroupsKeepsResources() async throws {
    let resources = #"[{"id":"r1","type":"host"},{"id":"r2","type":"subnet"}]"#
    let transport = ScriptedTransport([
        .ok(groupText("g1", ["p1"], resources: resources)), .ok(groupText("g1", ["p1", "p2"], resources: resources)),
    ])
    _ = try await repository(transport).setGroups(peerID: "p2", from: [], to: ["g1"])

    #expect(await transport.bodies.first?["resources"] == (try json(resources)))
}

@Test func newGroupsComeBeforeOldOnesGo() async throws {
    // One after another, and the peer is never without both.
    let transport = ScriptedTransport([
        .ok(groupText("g9", [])), .ok(groupText("g9", ["p1"])), .ok(groupText("g1", ["p1"])), .ok(groupText("g1", [])),
    ])
    let result = try await repository(transport).setGroups(peerID: "p1", from: ["g1", "g5"], to: ["g5", "g9"])

    #expect(result == GroupChangeResult(changed: ["g9", "g1"], failed: []))
    #expect(await transport.log == [
        "GET /api/groups/g9", "PUT /api/groups/g9", "GET /api/groups/g1", "PUT /api/groups/g1",
    ])
}

@Test func groupAlreadyAsWantedIsNotWritten() async throws {
    let transport = ScriptedTransport([.ok(groupText("g2", ["p1"])), .ok(groupText("g1", ["p2"]))])
    let result = try await repository(transport).setGroups(peerID: "p1", from: ["g1"], to: ["g2"])

    #expect(result == GroupChangeResult(changed: [], failed: []))
    #expect(await transport.log == ["GET /api/groups/g2", "GET /api/groups/g1"])
}

@Test func allGroupIsNeverWritten() async throws {
    let leaving = ScriptedTransport([.ok(groupText("g1", ["p1", "p2"], name: "All"))])
    #expect(try await repository(leaving).setGroups(peerID: "p1", from: ["g1"], to: [])
        == GroupChangeResult(changed: [], failed: ["g1"]))
    #expect(await leaving.log == ["GET /api/groups/g1"])

    let joining = ScriptedTransport([.ok(groupText("g1", ["p2"], name: "All"))])
    #expect(try await repository(joining).setGroups(peerID: "p1", from: [], to: ["g1"])
        == GroupChangeResult(changed: [], failed: ["g1"]))
    #expect(await joining.log == ["GET /api/groups/g1"])
}

@Test func partialGroupFailureIsReported() async throws {
    let transport = ScriptedTransport([
        .ok(groupText("g1", [])), .ok(groupText("g1", ["p1"])), .ok(groupText("g2", [])), .status(422),
    ])
    let result = try await repository(transport).setGroups(peerID: "p1", from: [], to: ["g1", "g2"])

    #expect(result == GroupChangeResult(changed: ["g1"], failed: ["g2"]))
}

@Test(arguments: [403, 404, 422, 500])
func oneFailedGroupDoesNotStopTheRest(_ status: Int) async throws {
    let transport = ScriptedTransport([.status(status), .ok(groupText("g2", [])), .ok(groupText("g2", ["p1"]))])
    let result = try await repository(transport).setGroups(peerID: "p1", from: [], to: ["g1", "g2"])

    #expect(result == GroupChangeResult(changed: ["g2"], failed: ["g1"]))
}

@Test func lostLoginOrServerStopsTheRest() async throws {
    let atGet = ScriptedTransport([.ok(groupText("g1", [])), .ok(groupText("g1", ["p1"])), .status(401)])
    #expect(try await repository(atGet).setGroups(peerID: "p1", from: ["g0"], to: ["g1", "g2", "g3"])
        == GroupChangeResult(changed: ["g1"], failed: ["g2", "g3", "g0"], stoppedBy: .unauthorized))
    #expect(await atGet.requests.count == 3)

    let atPut = ScriptedTransport([.ok(groupText("g1", [])), .failure(.cannotConnectToHost)])
    #expect(try await repository(atPut).setGroups(peerID: "p1", from: [], to: ["g1", "g2"])
        == GroupChangeResult(changed: [], failed: ["g1", "g2"], stoppedBy: .unreachable))
    #expect(await atPut.requests.count == 2)
}

@Test(arguments: [APIError.certificateChanged(old: "AA", new: "BB"), .certificateRejected])
func untrustedServerStopsTheRest(_ error: APIError) async throws {
    let transport = ScriptedTransport([.refused(error)])
    #expect(try await repository(transport).setGroups(peerID: "p1", from: ["g0"], to: ["g1", "g2"])
        == GroupChangeResult(changed: [], failed: ["g1", "g2", "g0"], stoppedBy: error))
    #expect(await transport.requests.count == 1)
}

@Test func failedJoinKeepsTheOldGroups() async throws {
    // Leaving anyway could put the peer in neither group. The other join still runs.
    let rejected = ScriptedTransport([
        .ok(groupText("g1", [])), .status(422), .ok(groupText("g2", [])), .ok(groupText("g2", ["p1"])),
    ])
    #expect(try await repository(rejected).setGroups(peerID: "p1", from: ["a1", "a2"], to: ["g1", "g2"])
        == GroupChangeResult(changed: ["g2"], failed: ["g1", "a1", "a2"]))
    #expect(await rejected.log == [
        "GET /api/groups/g1", "PUT /api/groups/g1", "GET /api/groups/g2", "PUT /api/groups/g2",
    ])

    let unreadable = ScriptedTransport([.ok(#"{"id":"g1","name":"lab","peers":7,"resources":[]}"#)])
    #expect(try await repository(unreadable).setGroups(peerID: "p1", from: ["a1"], to: ["g1"])
        == GroupChangeResult(changed: [], failed: ["g1", "a1"]))
    #expect(await unreadable.log == ["GET /api/groups/g1"])
}

@Test func joinFoundDoneAllowsTheLeave() async throws {
    let transport = ScriptedTransport([
        .ok(groupText("g1", [])), .failure(.timedOut), .ok(groupText("g1", ["p1"])),
        .ok(groupText("a1", ["p1"])), .ok(groupText("a1", [])),
    ])
    #expect(try await repository(transport).setGroups(peerID: "p1", from: ["a1"], to: ["g1"])
        == GroupChangeResult(changed: ["g1", "a1"], failed: []))
}

@Test func failedLeaveDoesNotStopOtherLeaves() async throws {
    let transport = ScriptedTransport([.status(403), .ok(groupText("a2", ["p1"])), .ok(groupText("a2", []))])
    #expect(try await repository(transport).setGroups(peerID: "p1", from: ["a1", "a2"], to: [])
        == GroupChangeResult(changed: ["a2"], failed: ["a1"]))
}

@Test func recordedGroupsStayWritable() async throws {
    // The server writes null for an empty list, with a count of 0.
    let url = try #require(Bundle.module.url(forResource: "groups", withExtension: "json", subdirectory: "Fixtures"))
    let groups = try JSONDecoder().decode([JSONValue].self, from: Data(contentsOf: url))
        .compactMap(NetBirdGroup.init).filter { !$0.isAll }
    #expect(groups.contains { $0.raw["resources"] == .null })
    for group in groups {
        let text = String(decoding: try JSONEncoder().encode(group.raw), as: UTF8.self)
        let transport = ScriptedTransport([.ok(text), .ok(groupText(group.id, ["new"]))])
        #expect(try await repository(transport).setGroups(peerID: "new", from: [], to: [group.id])
            == GroupChangeResult(changed: [group.id], failed: []))
    }
}

@Test func nullMembersWithCountZeroAreEmpty() async throws {
    let transport = ScriptedTransport([
        .ok(#"{"id":"g1","name":"lab","peers":null,"peers_count":0,"resources":null,"resources_count":0}"#),
        .ok(groupText("g1", ["p1"])),
    ])
    #expect(try await repository(transport).setGroups(peerID: "p1", from: [], to: ["g1"])
        == GroupChangeResult(changed: ["g1"], failed: []))
    #expect(await transport.bodies == [try json(#"{"name":"lab","peers":["p1"],"resources":[]}"#)])
}

@Test func unknownGroupOutcomeIsLookedUp() async throws {
    let done = ScriptedTransport([.ok(groupText("g1", [])), .failure(.timedOut), .ok(groupText("g1", ["p1"]))])
    #expect(try await repository(done).setGroups(peerID: "p1", from: [], to: ["g1"])
        == GroupChangeResult(changed: ["g1"], failed: []))
    #expect(await done.log == ["GET /api/groups/g1", "PUT /api/groups/g1", "GET /api/groups/g1"])

    let notDone = ScriptedTransport([.ok(groupText("g1", [])), .status(502), .ok(groupText("g1", []))])
    #expect(try await repository(notDone).setGroups(peerID: "p1", from: [], to: ["g1"])
        == GroupChangeResult(changed: [], failed: ["g1"]))

    let gone = ScriptedTransport([.ok(groupText("g1", [])), .failure(.timedOut), .failure(.timedOut)])
    #expect(try await repository(gone).setGroups(peerID: "p1", from: [], to: ["g1", "g2"])
        == GroupChangeResult(changed: [], failed: ["g2"], unknown: ["g1"], stoppedBy: .unreachable))
    #expect(await gone.requests.count == 3)
}

/// Refused is not the same as sent and never heard of again.
@Test func aLostGroupAnswerIsNotAFailure() async throws {
    // The rest goes on, but the peer must not leave without a certain join.
    let joining = ScriptedTransport([.ok(groupText("g1", [])), .failure(.networkConnectionLost), .status(500), .ok(groupText("g2", [])), .ok(groupText("g2", ["p1"]))])
    #expect(try await repository(joining).setGroups(peerID: "p1", from: ["a1"], to: ["g1", "g2"])
        == GroupChangeResult(changed: ["g2"], failed: ["a1"], unknown: ["g1"]))

    let leaving = ScriptedTransport([.ok(groupText("a1", ["p1"])), .failure(.networkConnectionLost), .failure(.networkConnectionLost)])
    #expect(try await repository(leaving).setGroups(peerID: "p1", from: ["a1", "a2"], to: [])
        == GroupChangeResult(changed: [], failed: ["a2"], unknown: ["a1"], stoppedBy: .unreachable))

    // Accepted, but the answer says nothing about the members.
    let unreadable = ScriptedTransport([.ok(groupText("g1", [])), .ok("{}"), .ok("{}")])
    #expect(try await repository(unreadable).setGroups(peerID: "p1", from: [], to: ["g1"])
        == GroupChangeResult(changed: [], failed: [], unknown: ["g1"]))
}

@Test(arguments: [
    #"{"id":"g1","name":"lab","peers":[{"id":"p2"},{"name":"no id"}],"resources":[]}"#,
    #"{"id":"g1","name":"lab","peers":"all","resources":[]}"#,
    #"{"id":"g1","name":"lab","resources":[]}"#,
    #"{"id":"g1","name":"lab","peers":[]}"#,
    #"{"id":"g1","name":"lab","peers":[],"resources":[{"type":"host"}]}"#,
    #"{"id":"g1","name":"lab","peers":[],"resources":[{"id":"r1"}]}"#,
    #"{"id":"g1","peers":[],"resources":[]}"#,
    #"{"id":"g2","name":"lab","peers":[],"resources":[]}"#,
    // Counts more than it shows, so somebody would be thrown out.
    #"{"id":"g1","name":"lab","peers":[{"id":"p2"}],"peers_count":2,"resources":[]}"#,
    #"{"id":"g1","name":"lab","peers":[],"resources":null,"resources_count":1}"#,
    // Null may also stand for a list the server could not load. Only a count of 0 says it is empty.
    #"{"id":"g1","name":"lab","peers":[],"resources":null}"#,
    #"{"id":"g1","name":"lab","peers":null,"resources":[]}"#,
    #"{"id":"g1","name":"lab","peers":null,"peers_count":"0","resources":[]}"#,
])
func groupThatCannotBeReadIsNotWritten(_ text: String) async throws {
    let transport = ScriptedTransport([.ok(text)])
    let result = try await repository(transport).setGroups(peerID: "p1", from: [], to: ["g1"])

    #expect(result == GroupChangeResult(changed: [], failed: ["g1"]))
    #expect(await transport.log == ["GET /api/groups/g1"])
}

@Test func groupsNeedAPeerID() async throws {
    let peers = try repository(ScriptedTransport([]))
    #expect(await failure { () throws(APIError) in
        try await peers.setGroups(peerID: "", from: [], to: ["g1"])
    } == .unexpectedResponse)
}

@Test func sameGroupsSendNothing() async throws {
    let result = try await repository(ScriptedTransport([])).setGroups(peerID: "p1", from: ["g1"], to: ["g1"])
    #expect(result == GroupChangeResult(changed: [], failed: []))
}
