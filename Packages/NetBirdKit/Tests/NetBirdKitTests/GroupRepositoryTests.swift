import Foundation
import NetBirdKit
import Testing

private func repository(_ transport: ScriptedTransport, isReadOnly: Bool = false) throws -> GroupRepository {
    GroupRepository(client: APIClient(
        address: try ServerAddress(parsing: "https://netbird.example.com"),
        credential: Credential.token("nbp_test"),
        isReadOnly: isReadOnly,
        transport: transport
    ))
}

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func group(_ text: String) throws -> NetBirdGroup {
    try #require(NetBirdGroup(raw: json(text)))
}

// MARK: - Loading and deleting

@Test func loadsAndDeletesGroups() async throws {
    let transport = ScriptedTransport([.ok("[\(groupText("g1", ["a"])),5]"), .ok(groupText("g1", ["a"])), .ok("{}")])
    let groups = try repository(transport)

    let all = try await groups.groups()
    #expect(all.items.map(\.id) == ["g1"])
    #expect(all.skipped == 1)
    #expect(try await groups.group(id: "g1").allPeerIDs == ["a"])
    try await groups.delete(id: "g?1")
    #expect(await transport.log == ["GET /api/groups", "GET /api/groups/g1", "DELETE /api/groups/g%3F1"])
}

@Test func answerAboutAnotherGroupIsRefused() async throws {
    let transport = ScriptedTransport([.ok(groupText("g2", [])), .ok(groupText("g2", []))])
    let groups = try repository(transport)
    let original = try group(groupText("g1", []))

    #expect(await failure { () throws(APIError) in try await groups.group(id: "g1") } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(adding: ["a"]), overwrite: true)
    } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/groups/g1", "GET /api/groups/g1"])
}

@Test func readOnlyModeChangesNoGroup() async throws {
    let groups = try repository(ScriptedTransport([]), isReadOnly: true)
    let original = try group(groupText("g1", []))

    #expect(await failure { () throws(APIError) in try await groups.create(name: "lab", peerIDs: []) } == .readOnly)
    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(), overwrite: false)
    } == .readOnly)
    #expect(await failure { () throws(APIError) in try await groups.delete(id: "g1") } == .readOnly)
}

// MARK: - Saving

@Test func onlyTheOwnMembersChange() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["a", "b", "x"])), .ok(groupText("g1", ["b", "x", "c"]))])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a", "b"])), change: GroupChange(adding: ["c"], removing: ["a"]), overwrite: false)

    guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
    #expect(saved.allPeerIDs == ["b", "x", "c"])
    #expect(await transport.log == ["GET /api/groups/g1", "PUT /api/groups/g1"])
    #expect(await transport.bodies == [try json(#"{"name":"lab","peers":["b","x","c"],"resources":[],"x_future":7}"#)])
}

@Test func resourcesGoBackAsTheyCame() async throws {
    let resources = #"[{"id":"r1","type":"host"},{"id":"r2","type":"subnet"}]"#
    let transport = ScriptedTransport([
        .ok(groupText("g1", ["a"], resources: resources)), .ok(groupText("g1", ["a"], name: "office", resources: resources)),
    ])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"], resources: resources)), change: GroupChange(name: "office"), overwrite: false)

    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.bodies == [try json(#"{"name":"office","peers":["a"],"resources":\#(resources),"x_future":7}"#)])
}

@Test func aNameChangedMeanwhileIsAConflict() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["a"], name: "theirs"))])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"])), change: GroupChange(name: "mine", adding: ["c"]), overwrite: false)

    guard case .conflict(let fields) = outcome else { Issue.record("\(outcome)"); return }
    #expect(fields == [FieldConflict(field: "name", mine: .string("mine"), theirs: .string("theirs"))])
    #expect(await transport.log == ["GET /api/groups/g1"])
}

@Test func overwritingTheNameKeepsTheirMembers() async throws {
    let transport = ScriptedTransport([
        .ok(groupText("g1", ["a", "x"], name: "theirs")), .ok(groupText("g1", ["a", "x"], name: "mine")),
    ])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"])), change: GroupChange(name: "mine"), overwrite: true)

    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.bodies == [try json(#"{"name":"mine","peers":["a","x"],"resources":[],"x_future":7}"#)])
}

/// The form hands over the name as it stands there. Not touched, it must not undo the new one of somebody else.
@Test(arguments: [nil, "lab"], [false, true])
func aNameNotEditedStaysTheirs(_ name: String?, _ overwrite: Bool) async throws {
    let transport = ScriptedTransport([
        .ok(groupText("g1", ["a"], name: "theirs")), .ok(groupText("g1", ["a", "c"], name: "theirs")),
    ])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"])), change: GroupChange(name: name, adding: ["c"]), overwrite: overwrite)

    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.bodies.first?["name"] == .string("theirs"))
}

@Test func aShortMemberListIsNotWritten() async throws {
    let transport = ScriptedTransport([
        .ok(#"{"id":"g1","name":"lab","peers":[{"id":"a"},{"id":"b"}],"peers_count":3,"resources":[]}"#),
    ])
    let groups = try repository(transport)
    let original = try group(groupText("g1", ["a", "b"]))

    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(adding: ["c"]), overwrite: true)
    } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/groups/g1"])
}

@Test func anEmptyGroupTakesMembers() async throws {
    let empty = #"{"id":"g1","name":"lab","peers":null,"peers_count":0,"resources":null,"resources_count":0}"#
    let transport = ScriptedTransport([.ok(empty), .ok(groupText("g1", ["a"]))])
    let outcome = try await repository(transport).save(group(empty), change: GroupChange(adding: ["a"]), overwrite: false)

    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.bodies == [try json(#"{"name":"lab","peers":["a"],"resources":[]}"#)])
}

@Test func allIsNeverWritten() async throws {
    let all = groupText("g1", ["a"], name: "All")
    // Also when it only became All after the form was opened.
    for original in [try group(all), try group(groupText("g1", ["a"]))] {
        for change in [GroupChange(name: "mine"), GroupChange(adding: ["c"]), GroupChange()] {
            let transport = ScriptedTransport([.ok(all)])
            let groups = try repository(transport)
            #expect(await failure { () throws(APIError) in
                try await groups.save(original, change: change, overwrite: true)
            } == .unexpectedResponse)
            #expect(await transport.log.allSatisfy { $0.hasPrefix("GET ") })
        }
    }

    let transport = ScriptedTransport([.ok(groupText("g1", ["a"]))])
    let groups = try repository(transport)
    let original = try group(groupText("g1", ["a"]))
    #expect(await failure { () throws(APIError) in try await groups.create(name: "All", peerIDs: []) } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(name: "All"), overwrite: true)
    } == .unexpectedResponse)
    #expect(await transport.log.allSatisfy { $0.hasPrefix("GET ") })
}

@Test func aMemberWhoLeftMeanwhileIsNoError() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["b"]))])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a", "b"])), change: GroupChange(removing: ["a"]), overwrite: false)

    guard case .saved(let current) = outcome else { Issue.record("\(outcome)"); return }
    #expect(current.allPeerIDs == ["b"])
    #expect(await transport.log == ["GET /api/groups/g1"])
}

@Test func aMemberBothAddedAndRemovedIsRefused() async throws {
    let groups = try repository(ScriptedTransport([]))
    let original = try group(groupText("g1", ["a"]))
    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(adding: ["a", "c"], removing: ["a"]), overwrite: false)
    } == .unexpectedResponse)
}

@Test func aLostAnswerAsksAgain() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["a"])), .failure(.timedOut), .ok(groupText("g1", ["a", "c"]))])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"])), change: GroupChange(adding: ["c"]), overwrite: false)

    guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
    #expect(current?.allPeerIDs == ["a", "c"])
    #expect(await transport.log == ["GET /api/groups/g1", "PUT /api/groups/g1", "GET /api/groups/g1"])
}

/// Accepted, but the answer does not show the change.
@Test(arguments: ["", "{}", groupText("g2", ["a", "c"]), groupText("g1", ["a"]), #"{"id":"g1","name":"lab"}"#])
func anAnswerWithoutTheChangeIsNotSaved(_ answer: String) async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["a"])), .ok(answer), .failure(.timedOut)])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"])), change: GroupChange(adding: ["c"]), overwrite: false)
    guard case .outcomeUnknown(current: nil) = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.log == ["GET /api/groups/g1", "PUT /api/groups/g1", "GET /api/groups/g1"])
}

@Test(arguments: [(422, APIError.rejected(message: "")), (500, .serverFailure(status: 500))])
func aRefusedGroupIsNotRepeated(_ status: Int, _ error: APIError) async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["a"])), .status(status)])
    let outcome = try await repository(transport)
        .save(group(groupText("g1", ["a"])), change: GroupChange(adding: ["c"]), overwrite: false)
    guard case .refused(error) = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.requests.count == 2)
}

@Test func aGroupChangeTurnedAwayThrows() async throws {
    let groups = try repository(ScriptedTransport([.ok(groupText("g1", ["a"])), .status(403)]))
    let original = try group(groupText("g1", ["a"]))
    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(adding: ["c"]), overwrite: false)
    } == .forbidden)
}

@Test func aGroupChangePastItsDeadlineIsNotSent() async throws {
    let transport = ScriptedTransport([])
    let groups = try repository(transport).limited(by: WriteDeadline(.now - .seconds(1)))
    let original = try group(groupText("g1", ["a"]))
    #expect(await failure { () throws(APIError) in
        try await groups.save(original, change: GroupChange(adding: ["c"]), overwrite: false)
    } == .deadlinePassed)
    #expect(await failure { () throws(APIError) in try await groups.create(name: "lab", peerIDs: []) } == .deadlinePassed)
}

// MARK: - Creating

@Test func createsAGroup() async throws {
    let transport = ScriptedTransport([.ok(groupText("g1", ["a", "b"]))])
    let outcome = try await repository(transport).create(name: "lab", peerIDs: ["a", "b"])

    guard case .created(let created) = outcome else { Issue.record("\(outcome)"); return }
    #expect(created.id == "g1")
    #expect(await transport.log == ["POST /api/groups"])
    #expect(await transport.bodies == [try json(#"{"name":"lab","peers":["a","b"]}"#)])
}

/// A server that fails or answers without the group may have made it all the same.
@Test(arguments: [.failure(.timedOut), .status(502), .status(500), .ok(""), .ok("{}")] as [ScriptedTransport.Answer])
func creatingNeverRepeats(_ answer: ScriptedTransport.Answer) async throws {
    let transport = ScriptedTransport([answer])
    let outcome = try await repository(transport).create(name: "lab", peerIDs: ["a"])

    guard case .outcomeUnknown = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.log == ["POST /api/groups"])
}

@Test func aTakenNameIsThrown() async throws {
    let groups = try repository(ScriptedTransport([.status(409)]))
    #expect(await failure { () throws(APIError) in
        try await groups.create(name: "lab", peerIDs: [])
    } == .rejected(message: ""))
}

// MARK: - What a screen reads

@Test func aGroupSaysWhatItHas() throws {
    let whole = try group(#"{"id":"g1","name":"lab","peers_count":1,"resources_count":2,"peers":[{"id":"a","name":"nas"}],"resources":[{"id":"r","type":"host"},{"id":"s","type":"host"}]}"#)
    #expect(whole.isEditable)
    #expect(whole.peers == [PeerReference(id: "a", name: "nas")])
    #expect(whole.peerCount == 1)
    #expect(whole.resourceCount == 2)

    // The count says more than the list, and what cannot be read does not hide the others.
    let short = try group(#"{"id":"g1","name":"lab","peers_count":3,"peers":[5,{"id":"a"}]}"#)
    #expect(!short.isEditable)
    #expect(short.peers == [PeerReference(id: "a", name: nil)])
    #expect(short.peerCount == 3)
    #expect(short.resourceCount == nil)

    #expect(try group(#"{"id":"g1","peers":[{"id":"a"}]}"#).peerCount == 1)
    #expect(try group(#"{"id":"g1"}"#).peerCount == nil)
}

@Test func setupKeysAreRead() async throws {
    let transport = ScriptedTransport([.ok(#"[{"id":"k1","auto_groups":["g1"]},5]"#)])
    let keys = try await repository(transport).setupKeys()
    #expect(keys.items.map(\.autoGroupIDs) == [["g1"]])
    #expect(keys.skipped == 1)
    #expect(await transport.log == ["GET /api/setup-keys"])
}
