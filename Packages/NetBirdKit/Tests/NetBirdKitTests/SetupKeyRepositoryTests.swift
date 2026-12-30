import Foundation
import NetBirdKit
import Testing

@Suite struct SetupKeyRepositoryTests {
    private func repository(_ transport: ScriptedTransport, isReadOnly: Bool = false) throws -> SetupKeyRepository {
        SetupKeyRepository(client: APIClient(
            address: try ServerAddress(parsing: "https://netbird.example.com"),
            credential: Credential.token("nbp_test"),
            isReadOnly: isReadOnly,
            transport: transport
        ))
    }

    private static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private static func keyText(_ id: String = "k1", groups: [String] = ["a"], revoked: Bool = false) -> String {
        let list = groups.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"id":"\#(id)","key":"A6160****","name":"lab","type":"reusable","expires":"2027-01-05T08:19:42.8Z","last_used":"0001-01-01T00:00:00Z","updated_at":"2026-12-29T08:19:42Z","state":"\#(revoked ? "revoked" : "valid")","valid":\#(!revoked),"revoked":\#(revoked),"used_times":3,"usage_limit":10,"ephemeral":false,"allow_extra_dns_labels":true,"auto_groups":[\#(list)],"x_future":7}"#
    }

    private func key(groups: [String] = ["a"], revoked: Bool = false) throws -> SetupKey {
        try #require(SetupKey(raw: Self.json(Self.keyText(groups: groups, revoked: revoked))))
    }

    private static func new(
        reusable: Bool = true, days: Int? = 7, limit: Int? = nil, groups: [String] = []
    ) -> NewSetupKey {
        NewSetupKey(
            name: "lab", isReusable: reusable, days: days, usageLimit: limit, autoGroupIDs: groups,
            isEphemeral: true, allowsExtraDNSLabels: false
        )
    }

    private static let groupList = ScriptedTransport.Answer.ok(
        "[\(groupText("all", ["p"], name: "All")),\(groupText("a", [])),\(groupText("b", []))]"
    )
    private static let created = ScriptedTransport.Answer.ok(#"{"id":"k1","name":"lab","key":"s3cret"}"#)

    // MARK: - Reading

    @Test func readsWhatTheServerSays() async throws {
        let transport = ScriptedTransport([.ok("[\(Self.keyText()),5]")])
        let list = try await repository(transport).keys()
        #expect(list.skipped == 1)
        #expect(await transport.log == ["GET /api/setup-keys"])

        let key = try #require(list.items.first)
        #expect(key.isReusable == true)
        #expect(key.isValid == true)
        #expect(key.isEphemeral == false)
        #expect(key.allowsExtraDNSLabels == true)
        #expect(key.state == "valid")
        #expect(key.usedTimes == 3)
        #expect(key.usageLimit == 10)
        #expect(key.neverExpires == false)
        #expect(key.expiresAt != nil)
        #expect(key.lastUsed == nil)
        #expect(key.type == "reusable")
        #expect(key.updatedAt == Date(timeIntervalSince1970: 1_798_532_382))
        #expect(key.isEditable)
        #expect(try #require(SetupKey(raw: Self.json(#"{"id":"k1","revoked":false}"#))).isEditable == false)
    }

    @Test func noExpiryIsNil() throws {
        let never = try #require(SetupKey(raw: Self.json(#"{"id":"k1","type":"one-off","expires":"0001-01-01T00:00:00Z"}"#)))
        #expect(never.expiresAt == nil)
        #expect(never.neverExpires == true)
        #expect(never.isReusable == false)

        // Not the same as never.
        for text in [#"{"id":"k1"}"#, #"{"id":"k1","type":"new","expires":"soon"}"#] {
            let unknown = try #require(SetupKey(raw: Self.json(text)))
            #expect(unknown.expiresAt == nil)
            #expect(unknown.neverExpires == nil)
            #expect(unknown.isReusable == nil)
        }
    }

    /// The server stores a limit of -1 too, and counts only for a reusable key.
    @Test func aLimitBelowOneIsUnlimited() throws {
        for (type, limit, isUnlimited) in [
            ("reusable", "0", true), ("reusable", "-1", true), ("reusable", "1", false), ("one-off", "1", false), ("one-off", "0", false),
            ("reusable", "null", nil), ("new", "0", nil), ("new", "3", false),
        ] as [(String, String, Bool?)] {
            let key = try #require(SetupKey(raw: Self.json(#"{"id":"k1","type":"\#(type)","usage_limit":\#(limit)}"#)))
            #expect(key.isUnlimited == isUnlimited, "\(type) \(limit)")
        }
    }

    // MARK: - Creating

    @Test func theKeyNeverStaysInRaw() async throws {
        let transport = ScriptedTransport([Self.groupList, Self.created])
        let outcome = try await repository(transport).create(Self.new(groups: ["a", "b", "a"]))

        guard case .created((let key, let secret)) = outcome else { Issue.record("\(outcome)"); return }
        #expect(key.name == "lab")
        #expect(key.raw["key"] == nil)
        #expect(secret.text == "s3cret")
        var dumped = ""
        dump(outcome, to: &dumped)
        #expect(!(dumped + "\(outcome)" + String(reflecting: outcome)).contains("s3cret"))
        #expect(await transport.log == ["GET /api/groups", "POST /api/setup-keys"])
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"lab","type":"reusable","expires_in":604800,"usage_limit":0,"auto_groups":["a","b"],
         "ephemeral":true,"allow_extra_dns_labels":false}
        """#)])
    }

    @Test func daysBecomeSecondsAndNilBecomesZero() async throws {
        let transport = ScriptedTransport(Array(repeating: Self.created, count: 3))
        let keys = try repository(transport)
        for days in [1, 365, nil] { _ = try await keys.create(Self.new(days: days)) }
        #expect(await transport.bodies.map { $0["expires_in"] } == [.int(86_400), .int(31_536_000), .int(0)])
    }

    @Test(arguments: [Int.min, -1, 0, 366, Int.max])
    func daysOutOfRangeAreRefused(_ days: Int) async throws {
        let keys = try repository(ScriptedTransport([]))
        #expect(await failure { () throws(APIError) in try await keys.create(Self.new(days: days)) } == .unexpectedResponse)
    }

    @Test func oneOffAlwaysSendsOne() async throws {
        let transport = ScriptedTransport(Array(repeating: Self.created, count: 3))
        let keys = try repository(transport)
        for limit in [nil, 1, 5] { _ = try await keys.create(Self.new(reusable: false, limit: limit)) }
        #expect(await transport.bodies.map { $0["usage_limit"] } == [.int(1), .int(1), .int(1)])
        #expect(await transport.bodies.allSatisfy { $0["type"] == .string("one-off") })
    }

    /// The server stores -1, and 0 would be unlimited.
    @Test func aLimitBelowOneIsRefused() async throws {
        let transport = ScriptedTransport([Self.created])
        let keys = try repository(transport)
        for limit in [Int.min, -1, 0] {
            #expect(await failure { () throws(APIError) in try await keys.create(Self.new(limit: limit)) } == .unexpectedResponse)
        }
        _ = try await keys.create(Self.new(limit: 1))
        #expect(await transport.bodies.map { $0["usage_limit"] } == [.int(1)])
    }

    /// The key comes only once. Without it, or after a lost answer, there may be one that nobody can use.
    @Test(arguments: [
        .ok(#"{"id":"k1","name":"lab"}"#), .ok(#"{"id":"k1","key":""}"#), .ok(#"{"key":"s3cret"}"#), .ok(""),
        // The form the list has.
        .ok(#"{"id":"k1","name":"lab","key":"A6160****"}"#),
        .failure(.timedOut), .status(500), .status(502),
    ] as [ScriptedTransport.Answer])
    func aSuccessWithoutTheKeyIsUnknown(_ answer: ScriptedTransport.Answer) async throws {
        let transport = ScriptedTransport([answer])
        let outcome = try await repository(transport).create(Self.new())
        guard case .outcomeUnknown = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.log == ["POST /api/setup-keys"])
    }

    /// "x" could be a group All that the list does not show.
    @Test(arguments: ["all", "x"])
    func allIsNeverSent(_ id: String) async throws {
        let transport = ScriptedTransport([Self.groupList, Self.groupList])
        let keys = try repository(transport)
        let original = try key()
        #expect(await failure { () throws(APIError) in try await keys.create(Self.new(groups: ["a", id])) } == .unexpectedResponse)
        #expect(await failure { () throws(APIError) in
            try await keys.setGroups(original, to: ["a", id], overwrite: true)
        } == .unexpectedResponse)
        #expect(await transport.log == ["GET /api/groups", "GET /api/groups"])
    }

    // MARK: - Changing the groups

    @Test func changesTheGroups() async throws {
        let transport = ScriptedTransport([Self.groupList, .ok(Self.keyText()), .ok(Self.keyText(groups: ["a", "b"]))])
        let outcome = try await repository(transport).setGroups(key(), to: ["b", "a"], overwrite: false)
        guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
        #expect(saved.autoGroupIDs == ["a", "b"])
        #expect(await transport.log == ["GET /api/groups", "GET /api/setup-keys/k1", "PUT /api/setup-keys/k1"])
        #expect(await transport.bodies == [try Self.json(#"{"auto_groups":["a","b"],"revoked":false,"x_future":7}"#)])
    }

    @Test func groupsThatAreAlreadySoSendNoPUT() async throws {
        let transport = ScriptedTransport([Self.groupList, .ok(Self.keyText(groups: ["b", "a"]))])
        let outcome = try await repository(transport).setGroups(key(), to: ["a", "b"], overwrite: false)
        guard case .saved = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.log == ["GET /api/groups", "GET /api/setup-keys/k1"])
    }

    @Test func groupsOfAKeyChangedByBothAreAConflict() async throws {
        let transport = ScriptedTransport([.ok(Self.keyText(groups: ["a", "b"]))])
        let outcome = try await repository(transport).setGroups(key(), to: [], overwrite: false)
        guard case .conflict(let fields) = outcome else { Issue.record("\(outcome)"); return }
        #expect(fields == [FieldConflict(field: "auto_groups", mine: .array([]), theirs: .array([.string("a"), .string("b")]))])

        let again = ScriptedTransport([.ok(Self.keyText(groups: ["a", "b"])), .ok(Self.keyText(groups: []))])
        let forced = try await repository(again).setGroups(key(), to: [], overwrite: true)
        guard case .saved = forced else { Issue.record("\(forced)"); return }
        #expect(await again.bodies.first?["auto_groups"] == .array([]))
    }

    @Test(arguments: [true, false])
    func changingGroupsNeverUnrevokes(_ overwrite: Bool) async throws {
        let transport = ScriptedTransport([.ok(Self.keyText(revoked: true))])
        let keys = try repository(transport)
        let original = try key()
        #expect(await failure { () throws(APIError) in
            try await keys.setGroups(original, to: [], overwrite: overwrite)
        } == .unexpectedResponse)
        #expect(await transport.log == ["GET /api/setup-keys/k1"])
    }

    /// Also an answer that has other groups than the ones sent.
    @Test(arguments: [.failure(.timedOut), .status(502), .ok("{}"), .ok(keyText()), .ok(keyText("k2", groups: ["b"]))] as [ScriptedTransport.Answer])
    func aLostChangeOfGroupsLooksAgain(_ answer: ScriptedTransport.Answer) async throws {
        let transport = ScriptedTransport([Self.groupList, .ok(Self.keyText()), answer, .ok(Self.keyText(groups: ["b"]))])
        let outcome = try await repository(transport).setGroups(key(), to: ["b"], overwrite: false)
        guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
        #expect(current?.autoGroupIDs == ["b"])
        #expect(await transport.log == ["GET /api/groups", "GET /api/setup-keys/k1", "PUT /api/setup-keys/k1", "GET /api/setup-keys/k1"])
    }

    @Test func aServerErrorAfterNewGroupsIsCheckedBeforeItCounts() async throws {
        func result(_ after: ScriptedTransport.Answer) async throws -> SaveOutcome<SetupKey> {
            try await repository(ScriptedTransport([Self.groupList, .ok(Self.keyText()), .status(500), after])).setGroups(key(), to: ["b"], overwrite: false)
        }
        let done = try await result(.ok(Self.keyText(groups: ["b"])))
        guard case .saved = done else { Issue.record("\(done)"); return }
        let open = try await result(.ok(Self.keyText()))
        guard case .refused(.serverFailure(status: 500)) = open else { Issue.record("\(open)"); return }
        let unclear = try await result(.failure(.timedOut))
        guard case .outcomeUnknown(current: nil) = unclear else { Issue.record("\(unclear)"); return }
    }

    /// Somebody revoked the key between the look and the change, which says `revoked: false`.
    @Test func newGroupsForAKeyRevokedMeanwhileAreRefused() async throws {
        let transport = ScriptedTransport([Self.groupList, .ok(Self.keyText()), .status(422)])
        let outcome = try await repository(transport).setGroups(key(), to: ["b"], overwrite: false)
        guard case .refused(.rejected(message: "")) = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.requests.count == 3)
    }

    // MARK: - Revoking

    @Test func aRevokeKeepsTheGroups() async throws {
        // Somebody else added b after the page was opened.
        let transport = ScriptedTransport([
            .ok(Self.keyText(groups: ["a", "b"])), .ok(Self.keyText(groups: ["a", "b"], revoked: true)),
        ])
        let outcome = try await repository(transport).revoke(key())
        guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
        #expect(saved.isRevoked == true)
        #expect(await transport.log == ["GET /api/setup-keys/k1", "PUT /api/setup-keys/k1"])
        #expect(await transport.bodies == [try Self.json(#"{"auto_groups":["a","b"],"revoked":true,"x_future":7}"#)])
    }

    /// The server would take both changes.
    @Test func aRevokedKeyIsNeverWritten() async throws {
        let transport = ScriptedTransport(Array(repeating: .ok(Self.keyText(groups: ["b"], revoked: true)), count: 3))
        let keys = try repository(transport)
        for original in [try key(), try key(revoked: true)] {
            let outcome = try await keys.revoke(original)
            guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
            #expect(saved.autoGroupIDs == ["b"])
        }
        let revoked = try key(groups: ["b"], revoked: true)
        #expect(await failure { () throws(APIError) in
            try await keys.setGroups(revoked, to: [], overwrite: true)
        } == .unexpectedResponse)
        #expect(await transport.log == Array(repeating: "GET /api/setup-keys/k1", count: 3))
    }

    /// The page can be wrong about it, the key loaded right before counts.
    @Test func aKeyThatOnlyLookedRevokedIsRevoked() async throws {
        let transport = ScriptedTransport([.ok(Self.keyText()), .ok(Self.keyText(revoked: true))])
        let outcome = try await repository(transport).revoke(key(revoked: true))
        guard case .saved = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.bodies.first?["revoked"] == .bool(true))
    }

    @Test(arguments: [.failure(.timedOut), .status(502), .ok("{}"), .ok(keyText()), .ok(keyText("k2", revoked: true))] as [ScriptedTransport.Answer])
    func aLostRevokeLooksAgain(_ answer: ScriptedTransport.Answer) async throws {
        let transport = ScriptedTransport([.ok(Self.keyText()), answer, .ok(Self.keyText(revoked: true))])
        let outcome = try await repository(transport).revoke(key())
        guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
        #expect(current?.isRevoked == true)
        #expect(await transport.log == ["GET /api/setup-keys/k1", "PUT /api/setup-keys/k1", "GET /api/setup-keys/k1"])
    }

    @Test func aServerErrorIsCheckedBeforeItCounts() async throws {
        let done = try await repository(ScriptedTransport([.ok(Self.keyText()), .status(500), .ok(Self.keyText(revoked: true))])).revoke(key())
        guard case .saved = done else { Issue.record("\(done)"); return }
        let open = try await repository(ScriptedTransport([.ok(Self.keyText()), .status(500), .ok(Self.keyText())])).revoke(key())
        guard case .refused(.serverFailure(status: 500)) = open else { Issue.record("\(open)"); return }
        let unclear = try await repository(ScriptedTransport([.ok(Self.keyText()), .status(500), .failure(.timedOut)])).revoke(key())
        guard case .outcomeUnknown(current: nil) = unclear else { Issue.record("\(unclear)"); return }
    }

    @Test func aRefusedRevokeIsNotRepeated() async throws {
        let transport = ScriptedTransport([.ok(Self.keyText()), .status(422)])
        let outcome = try await repository(transport).revoke(key())
        guard case .refused(.rejected(message: "")) = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.requests.count == 2)
    }

    /// A PUT without them would be refused, or would guess.
    @Test(arguments: [
        #"{"id":"k1","revoked":false}"#, #"{"id":"k1","auto_groups":["a"]}"#,
        #"{"id":"k1","auto_groups":[5],"revoked":false}"#, #"{"id":"k2","auto_groups":["a"],"revoked":false}"#,
    ])
    func anIncompleteKeyIsNotWritten(_ answer: String) async throws {
        let transport = ScriptedTransport([.ok(answer), .ok(answer)])
        let keys = try repository(transport)
        let original = try key()
        #expect(await failure { () throws(APIError) in try await keys.revoke(original) } == .unexpectedResponse)
        #expect(await failure { () throws(APIError) in
            try await keys.setGroups(original, to: [], overwrite: true)
        } == .unexpectedResponse)
        #expect(await transport.log == ["GET /api/setup-keys/k1", "GET /api/setup-keys/k1"])
    }

    // MARK: - All of them

    @Test func deletesByID() async throws {
        let transport = ScriptedTransport([.ok("{}")])
        try await repository(transport).delete(id: "k?1")
        #expect(await transport.log == ["DELETE /api/setup-keys/k%3F1"])
    }

    @Test func readOnlyRefusesAllFour() async throws {
        let keys = try repository(ScriptedTransport([]), isReadOnly: true)
        try await expectAllFourFail(keys, with: .readOnly)
    }

    @Test func aSetupKeyChangePastItsDeadlineIsNotSent() async throws {
        let keys = try repository(ScriptedTransport([])).limited(by: WriteDeadline(.now - .seconds(1)))
        try await expectAllFourFail(keys, with: .deadlinePassed)
    }

    private func expectAllFourFail(_ keys: SetupKeyRepository, with error: APIError) async throws {
        let original = try key()
        #expect(await failure { () throws(APIError) in try await keys.create(Self.new(groups: ["a"])) } == error)
        #expect(await failure { () throws(APIError) in try await keys.setGroups(original, to: ["b"], overwrite: false) } == error)
        #expect(await failure { () throws(APIError) in try await keys.revoke(original) } == error)
        #expect(await failure { () throws(APIError) in try await keys.delete(id: "k1") } == error)
    }
}
