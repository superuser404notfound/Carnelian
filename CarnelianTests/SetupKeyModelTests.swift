import Foundation
import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

/// One setup key as the server lists it.
nonisolated func keyText(
    _ id: String = "k1", name: String = "office", type: String = "reusable", state: String = "valid", expires: String = "2099-01-05T08:19:42Z",
    used: Int = 3, limit: Int = 10, groups: [String] = ["g-lab"], isRevoked: Bool = false
) -> String {
    let groups = groups.map { "\"\($0)\"" }.joined(separator: ",")
    return """
        {"id":"\(id)","key":"A6160****","name":"\(name)","type":"\(type)","state":"\(state)","valid":\(state == "valid"),"revoked":\(isRevoked),"expires":"\(expires)",\
        "used_times":\(used),"usage_limit":\(limit),"last_used":"0001-01-01T00:00:00Z","updated_at":"2026-12-29T08:19:42Z","ephemeral":false,\
        "allow_extra_dns_labels":false,"auto_groups":[\(groups)]}
        """
}

func setupKey(_ text: String = keyText()) throws -> SetupKey { try #require(SetupKey(raw: json(text))) }

/// An open server with the setup key "office", which has the group lab.
final class SetupKeyScene {
    let peers: PeerScene
    let keys: SetupKeyStore
    let groups: GroupStore
    var server: FakeServer { peers.server }
    var writes: [String] { peers.writes }
    var session: ServerSession { get throws { try peers.session } }
    static let list = "GET /api/setup-keys"

    init(rights: String = #""create":true,"read":true,"update":true,"delete":true"#) async throws {
        let all = #""setup_keys":{"create":true,"read":true,"update":true,"delete":true}"#
        #expect(userWithAllRights.contains(all))
        peers = try await PeerScene(user: userWithAllRights.replacing(all, with: "\"setup_keys\":{\(rights)}"))
        keys = SetupKeyStore(session: try peers.session)
        groups = GroupStore(session: try peers.session)
        show(keyText())
        await keys.load()
        await groups.load()
    }

    /// The keys from now on, in the list and one by one.
    func show(_ texts: String...) {
        server.answer(Self.list, 200, "[\(texts.joined(separator: ","))]")
        for text in texts {
            if let id = (try? json(text)).flatMap(SetupKey.init)?.id { server.answer("GET /api/setup-keys/\(id)", 200, text) }
        }
    }

    func page(_ id: String = "k1") throws -> SetupKeyModel { SetupKeyModel(id: id, keys: keys, groups: groups, session: try session) }

    func form() async throws -> (SetupKeyGroupsModel, SetupKeyModel) {
        let page = try page()
        await page.edit(try session)
        return (try #require(page.editing), page)
    }

    func rights() throws -> SetupKeyRights { SetupKeyRights(try session) }
    func body(_ line: String) throws -> JSONValue { try json(try #require(server.sent.last { $0.line == line }).body) }
}

@Suite(.timeLimit(.minutes(1)))
struct SetupKeyListTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aKeyShowsItsState() throws {
        let soon = now.addingTimeInterval(60).formatted(.iso8601), past = now.addingTimeInterval(-60).formatted(.iso8601)
        for (state, expires, isRevoked, status) in [
            ("valid", soon, false, .valid), ("expired", past, false, .expired), ("revoked", soon, true, .revoked), ("overused", soon, false, .usedUp),
            // The time was over after the list was loaded.
            ("valid", past, false, .expired),
            // The server goes on calling it expired.
            ("expired", past, true, .revoked),
            ("valid", "0001-01-01T00:00:00Z", false, .valid), ("asleep", soon, false, nil),
        ] as [(String, String, Bool, SetupKeyFilter.Status?)] {
            #expect(try setupKey(keyText(state: state, expires: expires, isRevoked: isRevoked)).status(now: now) == status, "\(state) \(expires)")
        }
    }

    @Test func theUsesAreSaidAsFarAsKnown() throws {
        for (type, used, limit, words) in [
            ("reusable", 3, 10, "3 of 10"), ("reusable", 3, 0, "3, no limit"), ("reusable", 3, -1, "3, no limit"), ("one-off", 0, 1, "0 of 1"),
        ] {
            #expect(text(try setupKey(keyText(type: type, used: used, limit: limit)).usesText) == words)
        }
        #expect(text(try setupKey(#"{"id":"k","used_times":2}"#).usesText) == "2, limit unknown")
        #expect(text(try setupKey(#"{"id":"k","type":"reusable","usage_limit":0}"#).usesText) == "Unknown")
    }

    @Test func neverIsOnlySaidWhenTheServerSaysIt() throws {
        let never = try setupKey(keyText(expires: "0001-01-01T00:00:00Z", used: 0)), bare = try setupKey(#"{"id":"k"}"#)
        #expect(text(never.expiryText()) == "Never expires")
        #expect(text(never.lastUseText) == "Never used")
        #expect(text(bare.expiryText()) == "Expiry unknown")
        #expect(text(bare.lastUseText) == "Unknown")
        // Used, but the server has no time for it.
        #expect(text(try setupKey(keyText(used: 3)).lastUseText) == "Unknown")
        #expect(text(try setupKey().expiryText()).hasPrefix("Expires on "))
        #expect(text(try setupKey(keyText(expires: "2020-01-05T08:19:42Z")).expiryText()).hasPrefix("Expired on "))
    }

    /// Its row is called "Expiry" already.
    @Test func thePageHasOnlyTheDateOfTheExpiry() throws {
        let key = try setupKey(), old = try setupKey(keyText(expires: "2020-01-05T08:19:42Z"))
        #expect(text(key.expiryDateText) == (try #require(key.expiresAt)).formatted(date: .long, time: .shortened))
        #expect(text(old.expiryDateText) == (try #require(old.expiresAt)).formatted(date: .long, time: .shortened))
        #expect(text(try setupKey(keyText(expires: "0001-01-01T00:00:00Z")).expiryDateText) == "Never")
        #expect(text(try setupKey(#"{"id":"k"}"#).expiryDateText) == "Unknown")
    }

    @Test func theTypeHasTheNameOfTheDashboard() throws {
        #expect(text(try setupKey().typeText) == "Reusable")
        #expect(text(try setupKey(keyText(type: "one-off")).typeText) == "One-off")
        #expect(text(try setupKey(keyText(type: "guest")).typeText) == "guest")
        #expect(text(try setupKey(#"{"id":"k"}"#).typeText) == "Unknown")
    }

    @Test func theListIsSearchedByNameAndFilteredByState() throws {
        let list = try ModelList<SetupKey>(raw: json("[\(keyText("b", name: "lab two")),\(keyText("a", name: "Lab one", state: "expired", expires: "2020-01-05T08:19:42Z")),\(keyText("c", name: "")),\(keyText("d", name: "office", state: "overused"))]"))
        #expect(SetupKeyListModel(list: list).visible.map(\.displayName) == ["c", "Lab one", "lab two", "office"])
        #expect(SetupKeyListModel(list: list, filter: SetupKeyFilter(text: " TWO lab")).visible.map(\.id) == ["b"])
        #expect(SetupKeyListModel(list: list, filter: SetupKeyFilter(status: .expired)).visible.map(\.id) == ["a"])
        #expect(SetupKeyListModel(list: list, filter: SetupKeyFilter(status: .valid, text: "lab")).visible.map(\.id) == ["b"])
        let model = SetupKeyListModel(list: list)
        #expect([nil, .valid, .expired, .revoked, .usedUp].map(model.count) == [4, 2, 1, 0, 1])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SetupKeyModelTests {
    private let put = "PUT /api/setup-keys/k1", delete = "DELETE /api/setup-keys/k1", one = "GET /api/setup-keys/k1"

    // MARK: Rights

    @Test func rightsFollowThePermissions() async throws {
        for (rights, edits, deletes, creates) in [
            (#""read":true"#, false, false, false), (#""read":true,"update":true"#, true, false, false),
            (#""read":true,"delete":true"#, false, true, false), (#""read":true,"create":true"#, false, false, true),
        ] {
            let scene = try await SetupKeyScene(rights: rights)
            let page = try scene.page(), session = try scene.session
            #expect(page.offersEditing(session) == edits)
            #expect(page.offersRevoking(session) == edits)
            #expect((page.revokeWarning(session) != nil) == edits)
            #expect(page.offersDeleting(session) == deletes)
            #expect((page.deleteWarning(session) != nil) == deletes)
            #expect(try scene.rights().creates == creates)
        }
    }

    /// Read-only mode can change while the page is open.
    @Test func readOnlyModeOffersNothing() async throws {
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        #expect(page.offersEditing(try scene.session))
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let session = try scene.session
        #expect(!page.offersEditing(session) && !page.offersRevoking(session) && !page.offersDeleting(session))
        #expect(!SetupKeyRights(session).creates)
    }

    @Test func aRevokedKeyHasOnlyDelete() async throws {
        let scene = try await SetupKeyScene()
        for state in ["revoked", "expired"] {
            scene.show(keyText(state: state, isRevoked: true))
            await scene.keys.load()
            let page = try scene.page(), session = try scene.session
            #expect(!page.offersEditing(session))
            #expect(!page.offersRevoking(session))
            #expect(page.offersDeleting(session))
        }
        // An expired one that nobody revoked can still be changed, the server takes it.
        scene.show(keyText(state: "expired"))
        await scene.keys.load()
        #expect(try scene.page().offersRevoking(try scene.session))
    }

    @Test func whatIsMissingCannotBeChanged() async throws {
        let scene = try await SetupKeyScene()
        scene.show(#"{"id":"k1","name":"office","revoked":false}"#)
        await scene.keys.load()
        let page = try scene.page(), session = try scene.session
        #expect(!page.offersEditing(session) && !page.offersRevoking(session))
        #expect(page.offersDeleting(session))
    }

    // MARK: The page

    @Test func thePageHasTheGroupsWithAWayToEach() async throws {
        let scene = try await SetupKeyScene()
        scene.show(keyText(groups: ["g-servers", "g-gone", "g-lab"]))
        await scene.keys.load()
        #expect(try scene.page().groups == [
            SetupKeyGroup(id: "g-gone", name: "g-gone", isListed: false), SetupKeyGroup(id: "g-lab", name: "lab", isListed: true),
            SetupKeyGroup(id: "g-servers", name: "servers", isListed: true),
        ])
        scene.show(#"{"id":"k1"}"#)
        await scene.keys.load()
        #expect(try scene.page().groups == nil)
    }

    // MARK: Revoking

    /// "In the list" would be false without a list.
    @Test func anIDInPlaceOfAGroupIsExplained() async throws {
        let scene = try await SetupKeyScene()
        #expect(try scene.page().groupsNote == nil)
        scene.show(keyText(groups: ["g-lab", "g-old"]))
        await scene.keys.load()
        #expect(try scene.page().groupsNote.map(text) == "Carnelian does not find every group in the list and shows an ID for it.")
        let groups = GroupStore(session: try scene.session)
        let page = SetupKeyModel(id: "k1", keys: scene.keys, groups: groups, session: try scene.session)
        // On its way.
        #expect(page.groupsNote == nil)
        scene.server.answer("GET /api/groups", 500)
        await groups.load()
        #expect(page.groupsNote.map(text) == "Carnelian could not read the groups, so it shows IDs in place of their names.")
        scene.show(keyText(groups: []))
        await scene.keys.load()
        #expect(page.groupsNote == nil)
    }

    @Test func revokingAsks() async throws {
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        let question = try #require(page.revokeWarning(try scene.session))
        #expect(text(question.title) == "Revoke the setup key “office”?")
        #expect(text(question.consequence) == "This is final. Nobody can add a device with this key any more, and it cannot be switched on again.\n\nPeers that were added with it stay in your network.")
        #expect(scene.writes.isEmpty)
        scene.server.answer(put, 200, keyText(state: "revoked", isRevoked: true))
        scene.server.answer(SetupKeyScene.list, 200, "[\(keyText(state: "revoked", isRevoked: true))]", onceSent: put)
        await question.perform()
        #expect(scene.writes == [put])
        #expect(page.key?.status() == .revoked)
        #expect(page.notice == nil)
    }

    /// The list does not come, but the server confirmed the key.
    @Test func aConfirmedRevokeShowsWithoutTheList() async throws {
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        scene.server.answer(put, 200, keyText(state: "revoked", isRevoked: true))
        scene.server.answer(SetupKeyScene.list, 500, onceSent: put)
        await (try #require(page.revokeWarning(try scene.session))).perform()
        #expect(page.key?.status() == .revoked)
        #expect(page.notice == nil)
    }

    @Test func aRefusedRevokeNamesDeleting() async throws {
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        scene.server.answer(put, 422, #"{"message":"can't add 'All' group to the setup key"}"#)
        await (try #require(page.revokeWarning(try scene.session))).perform()
        let notice = try #require(page.notice)
        #expect(text(notice.title) == "The setup key was not revoked")
        #expect(notice.sentences(try scene.rights()).map(text) == [
            "The server changes no setup key that has the auto-assigned group All or one that is gone. If that is the reason, delete the setup key instead. It stops working then too.",
            "The server gave this reason:",
        ])
        #expect(notice.quote == "“can't add 'All' group to the setup key”")
        #expect(page.noticeCount == 1)
        #expect(scene.writes == [put])
        // Not something they cannot do.
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        #expect(text(notice.sentences(try scene.rights())[0]).hasSuffix("If that is the reason, somebody who may delete setup keys has to delete it instead. It stops working then too."))
        // A newer list ends it.
        await page.refresh()
        #expect(page.notice == nil)
    }

    @Test func aLostRevokeSaysWhatIsKnown() async throws {
        for (answer, words) in [
            (keyText(), "The server did not confirm the change. This page shows what it has now."),
            (nil, "The server did not confirm the change, so it may have worked or not. Carnelian could not load the setup key again, so this page may show old values."),
        ] as [(String?, String)] {
            let scene = try await SetupKeyScene()
            let page = try scene.page()
            scene.server.fail(put, URLError(.networkConnectionLost))
            if answer == nil {
                scene.server.fail(one, URLError(.timedOut), after: put)
                scene.server.answer(SetupKeyScene.list, 500, onceSent: put)
            }
            await (try #require(page.revokeWarning(try scene.session))).perform()
            let notice = try #require(page.notice)
            #expect(text(notice.title) == "Result unknown")
            #expect(notice.sentences(try scene.rights()).map(text) == [words])
        }
        // The key came, only the list did not.
        let known = try await SetupKeyScene()
        let shown = try known.page()
        known.server.fail(put, URLError(.networkConnectionLost))
        known.server.answer(SetupKeyScene.list, 500, onceSent: put)
        await (try #require(shown.revokeWarning(try known.session))).perform()
        #expect(try #require(shown.notice).sentences(try known.rights()).map(text) == ["The server did not confirm the change. This page shows what it has now."])

        // It did work.
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        scene.server.fail(put, URLError(.networkConnectionLost))
        scene.server.answer(one, 200, keyText(state: "revoked", isRevoked: true), onceSent: put)
        scene.server.answer(SetupKeyScene.list, 500)
        await (try #require(page.revokeWarning(try scene.session))).perform()
        #expect(page.notice == nil)
        #expect(page.key?.status() == .revoked)
    }

    /// The standard text for this error blames a proxy.
    @Test func aKeyThatCannotBeReadIsNotRevoked() async throws {
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        scene.server.answer(one, 200, #"{"id":"k1","revoked":false}"#)
        await (try #require(page.revokeWarning(try scene.session))).perform()
        #expect(scene.writes.isEmpty)
        let notice = try #require(page.notice)
        #expect(text(notice.title) == "The setup key was not revoked")
        #expect(notice.sentences(try scene.rights()).map(text) == ["Carnelian could not check the setup key, so it changed nothing. Try again."])
    }

    // MARK: Deleting

    @Test func deletingAsks() async throws {
        let scene = try await SetupKeyScene()
        let page = try scene.page()
        let question = try #require(page.deleteWarning(try scene.session))
        #expect(text(question.title) == "Delete the setup key “office”?")
        #expect(text(question.consequence) == "Nobody can add a device with this key any more. This cannot be undone.\n\nPeers that were added with it stay in your network.")
        #expect(scene.writes.isEmpty)
        scene.server.answer(delete)
        scene.server.answer(SetupKeyScene.list, 200, "[]", onceSent: delete)
        await question.perform()
        #expect(scene.writes == [delete])
        #expect(page.isDeleted)
        #expect(page.key == nil)
    }

    @Test func theListDecidesWhetherItIsGone() async throws {
        for (list, isDeleted, title) in [
            ("[]", true, nil), ("[\(keyText())]", false, "The setup key was not deleted"), ("[5]", false, "Result unknown"), (nil, false, "Result unknown"),
        ] as [(String?, Bool, String?)] {
            let scene = try await SetupKeyScene()
            let page = try scene.page()
            scene.server.answer(delete, 500)
            scene.server.answer(SetupKeyScene.list, list == nil ? 500 : 200, list ?? "{}", onceSent: delete)
            await (try #require(page.deleteWarning(try scene.session))).perform()
            #expect(page.isDeleted == isDeleted)
            #expect(page.notice.map { text($0.title) } == title)
        }
    }

    // MARK: The groups

    @Test func theFormHasTheGroupsWithoutAll() async throws {
        let scene = try await SetupKeyScene()
        let (form, _) = try await scene.form()
        #expect(form.groups.map(\.displayName) == ["lab", "servers"])
        #expect(form.chosen == ["g-lab"])
    }

    @Test func nothingIsSavedWithoutAChange() async throws {
        let scene = try await SetupKeyScene()
        let (form, _) = try await scene.form()
        #expect(!form.canSave)
        await form.save()
        form.chosen = ["g-servers"]
        #expect(form.canSave)
        form.chosen = ["g-lab"]
        #expect(!form.canSave)
        #expect(scene.writes.isEmpty)
    }

    /// Somebody else changed them once more, and the answer has that.
    @Test func afterASaveThePageShowsTheGroupsThatCameBack() async throws {
        let scene = try await SetupKeyScene()
        let (form, page) = try await scene.form()
        form.chosen = ["g-lab", "g-servers"]
        scene.server.answer(put, 200, keyText(groups: ["g-servers", "g-lab"]))
        scene.server.answer(SetupKeyScene.list, 200, "[\(keyText(groups: ["g-servers"]))]", onceSent: put)
        await form.save()
        #expect(try scene.body(put) == json(#"{"auto_groups":["g-lab","g-servers"],"revoked":false}"#))
        #expect(form.isDone)
        page.finishEditing()
        #expect(page.groups?.map(\.name) == ["servers"])
        #expect(page.notice == nil)
    }

    @Test func withoutTheGroupsThereIsNoForm() async throws {
        let scene = try await SetupKeyScene()
        scene.server.answer("GET /api/groups", 500)
        let page = try scene.page()
        await page.edit(try scene.session)
        #expect(page.editing == nil)
        #expect(page.notice.map { text($0.title) } == "Groups not loaded")
    }

    enum Obstacle: CaseIterable { case gone, revoked, group, unread }

    /// The kit says the same for all of them, and its standard text blames a proxy.
    @Test(arguments: Obstacle.allCases) func aRefusedChangeOfGroupsSaysWhatIsTrue(_ obstacle: Obstacle) async throws {
        let scene = try await SetupKeyScene()
        let (form, _) = try await scene.form()
        form.chosen = ["g-lab", "g-servers"]
        // The group is bad too, but the key comes first.
        let withoutServers = "[\(groupText("All", ["p1"])),\(groupText("lab", []))]"
        if obstacle != .unread { scene.server.answer("GET /api/groups", 200, withoutServers) }
        switch obstacle {
        case .gone: scene.server.answer(SetupKeyScene.list, 200, "[]")
        case .revoked: scene.show(keyText(state: "revoked", isRevoked: true))
        case .group: break
        case .unread: scene.server.answer(one, 200, #"{"id":"k1"}"#)
        }
        await form.save()
        #expect(scene.writes.isEmpty)
        let (title, words) = switch obstacle {
        case .gone: ("This setup key is gone", "Someone deleted it meanwhile, so nothing was changed.")
        case .revoked: ("This setup key was revoked", "Someone revoked it meanwhile. Carnelian does not change a revoked key, so its groups are as they were.")
        case .group: ("Nothing was saved", "These groups are gone, are called All by now or could not be read, so they are no longer chosen: servers. Look at the choice before you save again.")
        case .unread: ("Nothing was saved", "Carnelian could not check the setup key and the groups, so it changed nothing. Try again.")
        }
        #expect(text(form.noticeTitle) == title)
        #expect(form.reason.map { text($0.text) } == words)
        #expect(form.noticeCount == 1)
        #expect(form.canSave == (obstacle == .unread))
        if obstacle == .group { #expect(form.chosen == ["g-lab"]) }
    }

    /// The entry that could not be read may be the chosen one. It goes from the choice, but not in silence.
    @Test func aGroupThatCannotBeReadIsNamed() async throws {
        let scene = try await SetupKeyScene()
        let (form, _) = try await scene.form()
        form.chosen = ["g-lab", "g-servers"]
        scene.server.answer("GET /api/groups", 200, "[\(groupText("lab", [])),5]")
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.chosen == ["g-lab"])
        #expect(form.reason.map { text($0.text) } == "These groups are gone, are called All by now or could not be read, so they are no longer chosen: servers. Look at the choice before you save again.")
    }

    /// The 422 comes from the server, because it happened between the look and the change.
    @Test func aKeyRevokedInTheLastMomentIsNamedToo() async throws {
        let scene = try await SetupKeyScene()
        let (form, page) = try await scene.form()
        form.chosen = []
        scene.server.answer(put, 422, #"{"message":"can't un-revoke a revoked setup key"}"#)
        scene.server.answer(SetupKeyScene.list, 200, "[\(keyText(state: "revoked", isRevoked: true))]", onceSent: put)
        await form.save()
        #expect(form.problem == .revoked)
        #expect(!form.canSave)
        page.editing = nil
        #expect(page.key?.status() == .revoked)
        #expect(page.notice == nil)
    }

    @Test func anotherRefusalHasTheWordsOfTheServer() async throws {
        let scene = try await SetupKeyScene()
        let (form, _) = try await scene.form()
        form.chosen = []
        scene.server.answer(put, 422, #"{"message":"too many"}"#)
        await form.save()
        #expect(text(form.noticeTitle) == "Nothing was saved")
        #expect(form.reason?.quote == "“too many”")
        #expect(form.canSave)
    }

    /// The server failed, and nobody knows what is left of it.
    @Test func withoutALookNothingIsClaimed() async throws {
        let scene = try await SetupKeyScene()
        let (form, page) = try await scene.form()
        form.chosen = []
        scene.server.answer(put, 500)
        scene.server.answer(SetupKeyScene.list, 500, onceSent: put)
        await form.save()
        #expect(text(form.noticeTitle) == "The change may not have been saved completely.")
        page.editing = nil
        #expect(page.notice.map { text($0.title) } == "Result unknown")
    }

    @Test func aLostSaveClosesTheFormAndSaysSo() async throws {
        let scene = try await SetupKeyScene()
        let (form, page) = try await scene.form()
        form.chosen = []
        scene.server.fail(put, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.isDone)
        page.finishEditing()
        #expect(page.notice.map { text($0.title) } == "Result unknown")
        #expect(page.notice?.sentences(try scene.rights()).map(text) == ["The server did not confirm the change. This page shows what it has now."])
        #expect(page.groups?.map(\.name) == ["lab"])
        #expect(scene.writes == [put])
    }

    @Test func somebodyElseChangedTheGroups() async throws {
        let scene = try await SetupKeyScene()
        let (form, page) = try await scene.form()
        form.chosen = []
        scene.show(keyText(groups: ["g-lab", "g-servers"]))
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.conflict != nil)
        #expect(!form.canSave)
        // Theirs: nothing is left to send.
        form.keepsOwn = false
        await form.save()
        #expect(form.isDone && scene.writes.isEmpty)
        page.finishEditing()
        #expect(page.groups?.map(\.name) == ["lab", "servers"])

        // The own ones win.
        scene.show(keyText())
        let (second, _) = try await scene.form()
        second.chosen = []
        scene.show(keyText(groups: ["g-lab", "g-servers"]))
        await second.save()
        second.keepsOwn = true
        scene.server.answer(put, 200, keyText(groups: []))
        await second.save()
        #expect(second.isDone)
        #expect(try scene.body(put) == json(#"{"auto_groups":[],"revoked":false}"#))
    }

    // MARK: A lock in between

    enum Way: CaseIterable { case groups, revoke, delete }

    @Test(arguments: Way.allCases, [true, false]) func noteAfterALock(_ way: Way, _ works: Bool) async throws {
        let scene = try await SetupKeyScene(), gate = Gate(), page = try scene.page(), session = try scene.session
        let line = way == .delete ? delete : put
        let answer = way == .groups ? keyText(groups: []) : keyText(state: "revoked", isRevoked: true)
        if works { scene.server.answer(line, 200, answer) } else { scene.server.answer(line, 403) }
        gate.close()
        scene.server.hold(line, at: gate)
        let perform: () async -> Void
        switch way {
        case .groups:
            await page.edit(session)
            let form = try #require(page.editing)
            form.chosen = []
            perform = form.save
        case .revoke: perform = try #require(page.revokeWarning(session)).perform
        case .delete: perform = try #require(page.deleteWarning(session)).perform
        }
        let change = Task { await perform() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await change.value
        let kind: ConfirmedChanges.Change = switch way {
        case .groups: .setupKey
        case .revoke: .setupKeyRevocation
        case .delete: .setupKeyDeletion
        }
        let note = try #require(scene.peers.app.changes.note)
        #expect(note == ConfirmedChanges.Note(change: kind, isDone: works))
        let title = switch (way, works) {
        case (.groups, true): "The setup key was changed"
        case (.groups, false): "Changing the setup key was interrupted"
        case (.revoke, true): "The setup key was revoked"
        case (.revoke, false): "Revoking was interrupted"
        case (.delete, true): "The setup key was deleted"
        case (.delete, false): "Deleting was interrupted"
        }
        #expect(text(ChangeNoteView(note: note).title) == title)
    }
}
