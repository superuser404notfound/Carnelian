import Foundation
import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

/// The groups of a `PeerScene`: `servers` has nas (p1), `lab` has router (p2). Nothing but the policy `web` uses one of them, servers.
final class GroupScene {
    let peers: PeerScene
    let groups: GroupStore
    let peerStore: PeerStore
    let session: ServerSession
    var server: FakeServer { peers.server }
    var writes: [String] { peers.writes }

    init(user: String = userWithAllRights) async throws {
        peers = try await PeerScene(user: user)
        peers.show(peerText(), peerText("p2", name: "router", groups: ["All", "lab"], ip: "100.64.0.2", ipv6: nil))
        session = try peers.session
        groups = GroupStore(session: session)
        peerStore = PeerStore(session: session)
        server.answer("GET /api/setup-keys", 200, "[]")
        server.answer("GET /api/users", 200, "[]")
        server.answer("GET /api/users/invites", 200, "[]")
        show(groupText("All", ["p1", "p2"]), groupText("servers", ["p1"]), groupText("lab", ["p2"]))
        await groups.load()
        await peerStore.load()
    }

    /// The groups from now on, in the list and one by one.
    func show(_ groups: String...) {
        server.answer("GET /api/groups", 200, "[\(groups.joined(separator: ","))]")
        for group in groups {
            if let id = (try? json(group)).flatMap(NetBirdGroup.init)?.id { server.answer("GET /api/groups/\(id)", 200, group) }
        }
    }

    func page(_ id: String, ownAddresses: Set<String> = []) -> GroupDetailModel {
        GroupDetailModel(id: id, groups: groups, peers: peerStore, session: session) { ownAddresses }
    }

    /// The form behind "Edit".
    func form(_ id: String = "g-servers", ownAddresses: Set<String> = []) async throws -> (GroupEditModel, GroupDetailModel) {
        let page = page(id, ownAddresses: ownAddresses)
        await page.edit(GroupRights(session))
        return (try #require(page.editing), page)
    }

    func newForm() async throws -> (GroupEditModel, NewGroupModel) {
        let new = NewGroupModel(groups: groups, peers: peerStore, session: session)
        await new.start()
        return (try #require(new.form), new)
    }

    /// The last body that was sent for `line`.
    func body(_ line: String) throws -> JSONValue { try json(try #require(server.sent.last { $0.line == line }).body) }
}

private func list(_ entries: String...) throws -> ModelList<NetBirdGroup> { try ModelList(raw: json("[\(entries.joined(separator: ","))]")) }

private func rights(_ operations: String, readOnly: Bool = false) async throws -> GroupRights {
    let scene = try await PeerScene(user: #"{"id":"user-one","permissions":{"modules":{"peers":{"read":true},"groups":{\#(operations)}}}}"#)
    if readOnly { try scene.model.setReadOnly(true, for: scene.home) }
    return GroupRights(try scene.session)
}

@Suite(.timeLimit(.minutes(1)))
struct GroupListTests {
    @Test func theListIsSearchedByName() throws {
        let list = try list(groupText("servers", []), groupText("Lab west", []), groupText("lab", []))
        #expect(GroupListModel(list: list).visible.map(\.name) == ["lab", "Lab west", "servers"])
        #expect(GroupListModel(list: list, text: " LAB ").visible.map(\.name) == ["lab", "Lab west"])
        #expect(GroupListModel(list: list, text: "west lab").visible.map(\.name) == ["Lab west"])
        #expect(GroupListModel(list: list, text: "g-").visible.isEmpty)
    }

    /// The web can give a second group the same name.
    @Test func twoGroupsWithOneNameAreBothThere() throws {
        let list = try list(groupText("lab", ["p1"], id: "b"), groupText("lab", [], id: "a"))
        #expect(GroupListModel(list: list).visible.map(\.id) == ["a", "b"])
    }

    @Test func theOriginIsKnownOrNot() throws {
        let origins = try list(
            groupText("a", [], more: #","issued":"jwt""#), groupText("b", [], more: #","issued":"integration""#),
            groupText("c", [], more: #","issued":"api""#), groupText("d", [], more: #","issued":"new""#), groupText("e", [])
        ).items.map(\.origin)
        #expect(origins == [.login, .integration, nil, nil, nil])
    }

    @Test func rightsAreSeparate() async throws {
        let all = #""read":true,"create":true,"update":true,"delete":true"#
        let (one, two, three) = (try await rights(all), try await rights(#""read":true,"create":true"#), try await rights(all, readOnly: true))
        #expect(one.creates && one.changes && one.deletes)
        #expect(two.creates && !two.changes && !two.deletes)
        #expect(!three.creates && !three.changes && !three.deletes)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct GroupPageTests {
    @Test func membersHaveTheNamesOfTheirPeers() async throws {
        let scene = try await GroupScene()
        scene.show(groupText("servers", ["p2", "p1", "p9"]))
        let page = scene.page("g-servers")
        await page.refresh()
        #expect(page.members.map(\.name) == ["n", "nas", "router"])
        // The one that only the group knows has no page.
        #expect(page.members.map(\.isListed) == [false, true, true])
    }

    // MARK: Used by

    private let using = #"{"id":"k","name":"lab key","auto_groups":["g-lab"]}"#

    @Test func thePageSaysWhatUsesTheGroup() async throws {
        let scene = try await GroupScene()
        scene.server.answer("GET /api/policies", 200, "[\(policyText("web", group: "lab"))]")
        scene.server.answer("GET /api/setup-keys", 200, "[\(using)]")
        scene.server.answer("GET /api/users", 200, #"[{"id":"u1","name":"Kim","auto_groups":["g-lab"]}]"#)
        let page = scene.page("g-lab")
        #expect(page.use == nil)
        await page.refresh()
        #expect(page.use?.usage.policyNames == ["web"])
        #expect(page.use?.usage.setupKeyNames == ["lab key"])
        #expect(page.use?.usage.userNames == ["Kim"])
        #expect(page.use?.isComplete == true)
    }

    enum Gap: CaseIterable { case failed, forbidden, brokenEntry, unreadableEntry }

    @Test(arguments: Gap.allCases) func whatCouldNotBeReadIsSaid(_ gap: Gap) async throws {
        let modules = ["peers", "groups", "policies", "users"].map { #""\#($0)":{"read":true,"update":true,"delete":true}"# }.joined(separator: ",")
        let scene = try await gap == .forbidden ? GroupScene(user: #"{"id":"user-one","permissions":{"modules":{\#(modules)}}}"#) : GroupScene()
        switch gap {
        case .failed: scene.server.answer("GET /api/setup-keys", 500)
        case .forbidden: break
        case .brokenEntry: scene.server.answer("GET /api/setup-keys", 200, "[5]")
        case .unreadableEntry: scene.server.answer("GET /api/setup-keys", 200, #"[{"id":"k"}]"#)
        }
        let page = scene.page("g-lab")
        await page.refresh()
        let use = try #require(page.use)
        #expect(!use.isComplete)
        #expect(!use.isUsed)
        #expect(use.unread == (gap == .failed || gap == .forbidden ? [.setupKeys] : []))
        #expect(use.unreadEntries == (gap == .brokenEntry || gap == .unreadableEntry ? 1 : 0))
        #expect(scene.server.lines.contains("GET /api/setup-keys") == (gap != .forbidden))
        // The server decides then.
        #expect(page.offersDeletion(GroupRights(scene.session)))
    }

    // MARK: Deleting

    @Test func aUsedGroupHasNoDelete() async throws {
        let scene = try await GroupScene()
        let rights = GroupRights(scene.session)
        let (used, free) = (scene.page("g-servers"), scene.page("g-lab"))
        // Nobody has looked yet.
        #expect(!free.offersDeletion(rights))
        await used.refresh()
        await free.refresh()
        #expect(!used.offersDeletion(rights))
        #expect(free.offersDeletion(rights))
        // Used only since the page was opened.
        scene.server.answer("GET /api/setup-keys", 200, "[\(using)]")
        #expect(await free.deleteWarning() == nil)
        #expect(free.use?.usage.setupKeyNames == ["lab key"])
        #expect(!free.offersDeletion(rights))
    }

    @Test func allAndTheGroupOfAnIntegrationStay() async throws {
        let scene = try await GroupScene()
        scene.server.answer("GET /api/policies", 200, "[]")
        scene.show(groupText("All", []), groupText("a", [], more: #","issued":"integration""#), groupText("b", [], more: #","issued":"jwt""#))
        for (id, isOffered) in [("g-All", false), ("g-a", false), ("g-b", true)] {
            let page = scene.page(id)
            await page.refresh()
            #expect(page.offersDeletion(GroupRights(scene.session)) == isOffered, "\(id)")
        }
    }

    /// Asked with the number from now, not from when the page was opened.
    @Test func theQuestionNamesTheNumberOfPeers() async throws {
        let scene = try await GroupScene()
        for (group, says) in [
            (groupText("lab", []), "No peer is in this group."), (groupText("lab", ["p2"]), "1 peer is in this group."), (groupText("lab", ["p1", "p2"]), "2 peers are in this group."),
            (#"{"id":"g-lab","name":"lab"}"#, "could not read how many"),
        ] {
            let page = scene.page("g-lab")
            scene.show(group)
            let warning = try #require(await page.deleteWarning())
            #expect(text(warning.title) == "Delete the group “lab”?")
            #expect(text(warning.consequence).contains(says))
            #expect(text(warning.consequence).contains("the server refuses"))
        }
        #expect(scene.writes.isEmpty)
    }

    /// The server deletes the group in spite of them. Whoever accepts one then has a group that is gone.
    @Test func theQuestionNamesTheOpenInvites() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab"), refuses = "the server refuses and keeps it."
        #expect(try text(#require(await page.deleteWarning()).consequence).hasSuffix(refuses))
        scene.server.answer("GET /api/users/invites", 200, "[\(inviteText(groups: ["g-lab"])),\(inviteText("i-lee", email: "lee@new.example", groups: ["g-servers"]))]")
        #expect(try text(#require(await page.deleteWarning()).consequence).hasSuffix(refuses + "\n\nOpen invites do not keep the server from deleting the group. These have this group: Kim. Whoever accepts one later gets a deleted group, and Carnelian cannot change or block this user then."))
        #expect(scene.writes.isEmpty)
    }

    private static let unchecked = "Carnelian could not check all open invites, and they do not keep the server from deleting the group. If one has this group, whoever accepts it later gets a deleted group, and Carnelian cannot change or block this user then."

    @Test(arguments: ["failed", "broken entry", "no groups"]) func invitesThatCouldNotBeReadAreSaid(_ gap: String) async throws {
        let scene = try await GroupScene()
        switch gap {
        case "failed": scene.server.answer("GET /api/users/invites", 500)
        case "broken entry": scene.server.answer("GET /api/users/invites", 200, "[5]")
        default: scene.server.answer("GET /api/users/invites", 200, #"[{"id":"i"}]"#)
        }
        #expect(try text(#require(await scene.page("g-lab").deleteWarning()).consequence).hasSuffix("\n\n" + Self.unchecked))
    }

    @Test func whoMayNotReadInvitesHearsThatNobodyLooked() async throws {
        let users = #""users":{"create":true,"read":true,"update":true,"delete":true}"#
        #expect(userWithAllRights.contains(users))
        let scene = try await GroupScene(user: userWithAllRights.replacing(users, with: #""users":{}"#))
        #expect(try text(#require(await scene.page("g-lab").deleteWarning()).consequence).hasSuffix("\n\n" + Self.unchecked))
        #expect(!scene.server.lines.contains("GET /api/users/invites"))
    }

    @Test func anOldNumberIsCalledOld() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab")
        #expect(try !text(#require(await page.deleteWarning()).consequence).contains("old"))
        scene.server.answer("GET /api/groups", 500)
        #expect(try text(#require(await page.deleteWarning()).consequence).contains("1 peer is in this group. It stays in the network.\n\nCarnelian could not load the group again, so this number may be old."))
    }

    /// Pulled down while the look before the question was on its way. The newer one counts.
    @Test func anOvertakenLookIsNotTheAnswer() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab")
        await page.refresh()
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/setup-keys", at: gate)
        let question = Task { await page.deleteWarning() }
        await gate.waitForArrival()
        scene.server.answer("GET /api/setup-keys", 200, "[\(using)]")
        let refresh = Task { await page.refresh() }
        await wait(atMost: .seconds(5)) { scene.server.lines.count { $0 == "GET /api/setup-keys" } == 3 }
        gate.open()
        #expect(await question.value == nil)
        await refresh.value
        #expect(page.use?.isUsed == true)
    }

    /// Pulled down at the same time. The list is as new as it can be.
    @Test func anOvertakenLoadIsNoFailedOne() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab")
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/groups", at: gate)
        let question = Task { await page.deleteWarning() }
        await gate.waitForArrival()
        scene.server.hold("GET /api/groups", at: Gate())
        await scene.groups.load()
        gate.open()
        #expect(try !text(#require(await question.value).consequence).contains("old"))
    }

    /// Even if the list cannot be loaded afterwards.
    @Test func aDeletedGroupLeavesTheList() async throws {
        let scene = try await GroupScene()
        scene.server.answer("DELETE /api/groups/g-lab")
        let page = scene.page("g-lab")
        let warning = try #require(await page.deleteWarning())
        scene.server.answer("GET /api/groups", 500)
        await warning.perform()
        #expect(page.isDeleted)
        #expect(page.group == nil)
        #expect(scene.groups.list?.items.map(\.name) == ["All", "servers"])
        #expect(scene.writes == ["DELETE /api/groups/g-lab"])
        // The peers show their groups.
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == 2)
    }

    @Test func aRefusedDeletionShowsTheReason() async throws {
        let scene = try await GroupScene()
        let reason = "group has been linked to route: office"
        scene.server.answer("DELETE /api/groups/g-lab", 400, #"{"message":"\#(reason)"}"#)
        let page = scene.page("g-lab")
        await (try #require(await page.deleteWarning())).perform()
        #expect(!page.isDeleted)
        #expect(page.deleteProblem == .rejected(message: reason))
        #expect(ErrorText(try #require(page.deleteProblem)).quote == "“\(reason)”")
        #expect(page.report == nil)
        #expect(page.noticeCount == 1)
        #expect(page.group != nil)
    }

    enum Doubt: CaseIterable { case lost, failure, gone, refused }

    /// The group may be gone after each of these. The server refuses an unknown one like one that is in use.
    @Test(arguments: Doubt.allCases, [true, false]) func theListDecidesWhetherItIsGone(_ doubt: Doubt, _ isGone: Bool) async throws {
        let scene = try await GroupScene()
        switch doubt {
        case .lost: scene.server.fail("DELETE /api/groups/g-lab", URLError(.networkConnectionLost))
        case .failure: scene.server.answer("DELETE /api/groups/g-lab", 500)
        case .gone: scene.server.answer("DELETE /api/groups/g-lab", 404)
        case .refused: scene.server.answer("DELETE /api/groups/g-lab", 400, #"{"message":"group: g-lab not found"}"#)
        }
        let page = scene.page("g-lab")
        let warning = try #require(await page.deleteWarning())
        if isGone { scene.show(groupText("servers", ["p1"])) }
        await warning.perform()
        #expect(page.isDeleted == isGone)
        #expect(page.report == (!isGone && doubt == .lost ? GroupSaveReport(isReloaded: true, isUnknown: true) : nil))
        #expect((page.deleteProblem != nil) == (!isGone && doubt != .lost))
        #expect(scene.writes.count == 1)
    }

    /// It may be the entry that could not be read.
    @Test(arguments: Doubt.allCases) func aListWithABrokenEntryDoesNotSayThatTheGroupIsGone(_ doubt: Doubt) async throws {
        let scene = try await GroupScene()
        switch doubt {
        case .lost: scene.server.fail("DELETE /api/groups/g-lab", URLError(.networkConnectionLost))
        case .failure: scene.server.answer("DELETE /api/groups/g-lab", 500)
        case .gone: scene.server.answer("DELETE /api/groups/g-lab", 404)
        case .refused: scene.server.answer("DELETE /api/groups/g-lab", 400, #"{"message":"group has been linked to route: office"}"#)
        }
        let page = scene.page("g-lab")
        let warning = try #require(await page.deleteWarning())
        scene.server.answer("GET /api/groups", 200, "[5,\(groupText("servers", ["p1"]))]")
        await warning.perform()
        #expect(!page.isDeleted)
        #expect(page.tooLate(isOffered: false).map(text) == "Carnelian does not find this group")
    }

    /// Without the list nobody knows, so "was not deleted" would be a guess.
    @Test(arguments: [true, false]) func aFailedDeletionWithoutTheListIsUnknown(_ isLost: Bool) async throws {
        let scene = try await GroupScene()
        if isLost { scene.server.fail("DELETE /api/groups/g-lab", URLError(.networkConnectionLost)) } else { scene.server.answer("DELETE /api/groups/g-lab", 500) }
        let page = scene.page("g-lab")
        let warning = try #require(await page.deleteWarning())
        scene.server.answer("GET /api/groups", 500)
        await warning.perform()
        #expect(!page.isDeleted)
        #expect(page.deleteProblem == nil)
        #expect(page.report == GroupSaveReport(isReloaded: false, isUnknown: true))
    }

    @Test func readOnlyModeStopsAnOpenQuestion() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab")
        let warning = try #require(await page.deleteWarning())
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        await warning.perform()
        #expect(page.deleteProblem == .readOnly)
        #expect(scene.writes.isEmpty)
    }

    /// The page and its stores stay when the mode changes, and only the view gets the changed session.
    @Test func anOpenPageFollowsReadOnlyMode() async throws {
        let scene = try await GroupScene()
        let app = scene.peers.model, home = scene.peers.home
        try app.setReadOnly(true, for: home)
        let old = try scene.peers.session
        let groups = GroupStore(session: old)
        let page = GroupDetailModel(id: "g-lab", groups: groups, peers: PeerStore(session: old), session: old) { [] }
        await page.refresh()
        await page.edit(GroupRights(old))
        #expect(page.editing == nil)

        try app.setReadOnly(false, for: home)
        await page.edit(GroupRights(try scene.peers.session))
        let form = try #require(page.editing)
        scene.server.answer("PUT /api/groups/g-lab", 200, groupText("cellar", ["p2"], id: "g-lab"))
        form.name = "cellar"
        await form.save()
        #expect(form.report?.isEmpty == true)
        #expect(scene.writes == ["PUT /api/groups/g-lab"])
        page.finishEditing()
        let warning = try #require(await page.deleteWarning())

        try app.setReadOnly(true, for: home)
        await warning.perform()
        #expect(page.deleteProblem == .readOnly)
        await page.edit(GroupRights(try scene.peers.session))
        #expect(page.editing == nil)
        #expect(scene.writes.count == 1)
    }

    /// The new form comes from the menu's own stores.
    @Test func aNewGroupFollowsReadOnlyMode() async throws {
        let scene = try await GroupScene()
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let old = try scene.peers.session
        let new = NewGroupModel(groups: GroupStore(session: old), peers: PeerStore(session: old), session: old)
        try scene.peers.model.setReadOnly(false, for: scene.peers.home)
        await new.start()
        let form = try #require(new.form)
        scene.server.answer("POST /api/groups", 200, groupText("cellar", []))
        form.name = "cellar"
        await form.save()
        #expect(scene.writes == ["POST /api/groups"])
    }

    @Test func aTapThatCameTooLateIsSaid() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab")
        let rights = GroupRights(scene.session)
        #expect(page.tooLate(isOffered: true) == nil)
        // The server does not send every member any more.
        scene.show(groupText("lab", ["p2"], count: 2))
        await page.edit(rights)
        #expect(page.editing == nil)
        #expect(!page.offersEditing(rights))
        #expect(page.tooLate(isOffered: false).map(text) == "This group has changed meanwhile. The page shows how it is now.")
        scene.show(groupText("servers", ["p1"]))
        await page.edit(rights)
        #expect(page.tooLate(isOffered: false).map(text) == "This group is gone")
        scene.peers.model.lock()
        #expect(page.tooLate(isOffered: false) == nil)
    }

    @Test func nobodyIsAskedAfterTheSession() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-lab")
        await page.refresh()
        scene.peers.model.lock()
        #expect(await page.deleteWarning() == nil)
        await page.edit(GroupRights(scene.session))
        #expect(page.editing == nil)
        #expect(!page.isPreparing)
    }

    /// A lock takes the view away with the form open. The data of the session must not stay in memory.
    @Test func thePageAndItsFormAreReleased() async throws {
        let scene = try await PeerScene()
        weak var page: GroupDetailModel?
        weak var form: GroupEditModel?
        weak var store: GroupStore?
        func open() async throws {
            let session = try scene.session
            let groups = GroupStore(session: session)
            await groups.load()
            let opened = GroupDetailModel(id: "g-lab", groups: groups, peers: PeerStore(session: session), session: session)
            await opened.refresh()
            await opened.edit(GroupRights(session))
            (page, form, store) = (opened, opened.editing, groups)
            #expect(form != nil)
        }
        try await open()
        scene.model.lock()
        #expect(page == nil)
        #expect(form == nil)
        #expect(store == nil)
    }
}
