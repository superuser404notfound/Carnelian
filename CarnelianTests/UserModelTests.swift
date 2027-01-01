import Foundation
import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

/// Ada is the owner and uses the app, Kim has the role User, the group lab and the peer laptop. Changes of groups move the peers.
final class UserScene {
    let peers: PeerScene
    let users: UserStore
    let peerStore: PeerStore
    let groups: GroupStore
    let session: ServerSession
    var server: FakeServer { peers.server }
    var writes: [String] { peers.writes }

    init(user: String = userWithAllRights, readsAccount: Bool = true) async throws {
        peers = try await PeerScene(user: !readsAccount ? user : user.replacing(#""peers":{"#, with: #""accounts":{"read":true},"peers":{"#))
        peers.show(peerText(more: #","user_id":"""#), peerText("p2", name: "laptop", ip: "100.64.0.2", ipv6: nil, more: #","user_id":"u-kim""#))
        session = try peers.session
        users = UserStore(session: session)
        peerStore = PeerStore(session: session)
        groups = GroupStore(session: session)
        account()
        show(meText, userText(groups: ["g-lab"]))
        await users.load()
        await peerStore.load()
        await groups.load()
    }

    func show(_ users: String...) { server.answer("GET /api/users", 200, "[\(users.joined(separator: ","))]") }

    /// What the list says once a change has arrived.
    func show(_ users: String..., onceSent line: String) { server.answer("GET /api/users", 200, "[\(users.joined(separator: ","))]", onceSent: line) }

    func account(movesPeers: Bool = true, builtInLogin: Bool = false) {
        server.answer("GET /api/accounts", 200, #"[{"id":"a","settings":{"groups_propagation_enabled":\#(movesPeers),"embedded_idp_enabled":\#(builtInLogin)}}]"#)
    }

    func page(_ id: String = "u-kim", ownAddresses: Set<String> = []) -> UserDetailModel {
        UserDetailModel(id: id, users: users, peers: peerStore, groups: groups, session: session) { ownAddresses }
    }

    /// The form behind "Edit".
    func form(_ id: String = "u-kim", ownAddresses: Set<String> = []) async throws -> (UserEditModel, UserDetailModel) {
        let page = page(id, ownAddresses: ownAddresses)
        await page.edit(session)
        return (try #require(page.editing), page)
    }

    /// The last body that was sent for `line`.
    func body(_ line: String) throws -> JSONValue { try json(try #require(server.sent.last { $0.line == line }).body) }
}

private func list(_ entries: String...) throws -> ModelList<User> { try ModelList(raw: json("[\(entries.joined(separator: ","))]")) }

@Suite(.timeLimit(.minutes(1)))
struct UserListTests {
    private func model(_ change: (inout UserFilter) -> Void = { _ in }) throws -> UserListModel {
        var filter = UserFilter()
        change(&filter)
        return UserListModel(list: try list(
            userText("b", name: "bo", role: "admin"), userText("a", name: "Ann", status: "invited"), userText("c", name: "Cleo", isPending: true),
            userText("d", name: "Dan", status: "blocked", isBlocked: true), userText("e", name: "", role: "king"), userText("s", name: "runner", role: "admin", isService: true)
        ), filter: filter)
    }

    @Test func serviceUsersHaveTheirOwnList() throws {
        // Whoever waits comes first, the others by name. Without one the email stands in.
        #expect(try model().visible.map(\.displayName) == ["Cleo", "Ann", "bo", "Dan", "e@example.com"])
        #expect(try model { $0.kind = .service }.visible.map(\.displayName) == ["runner"])
        #expect(try model().count(of: .people) == 5)
        #expect(try model().count(of: .service) == 1)
    }

    @Test func theListIsSearchedByNameAndEmail() throws {
        #expect(try model { $0.text = " ANN " }.visible.map(\.id) == ["a"])
        #expect(try model { $0.text = "example b" }.visible.map(\.id) == ["b"])
        #expect(try model { $0.text = "king" }.visible.isEmpty)
    }

    @Test func theListIsFilteredByStatusAndRole() throws {
        for (status, id) in [(UserFilter.Status.pending, "c"), (.invited, "a"), (.blocked, "d")] {
            #expect(try model { $0.status = status }.visible.map(\.id) == [id])
            #expect(try model().count(status) == 1)
        }
        // Waiting is not active, whatever the status says.
        #expect(try model { $0.status = .active }.visible.map(\.id) == ["b", "e"])
        #expect(try model { $0.role = "admin" }.visible.map(\.id) == ["b"])
        // The ones the app knows in their order, then the others.
        #expect(try model().roles == ["admin", "user", "king"])
        #expect(try model { $0.kind = .service }.roles == ["admin"])
        #expect(UserFilter(kind: .service).isEmpty)
        #expect(!UserFilter(status: .active).isEmpty)
    }

    @Test func onlyPendingApprovalDecidesWhoWaits() throws {
        let states = try list(
            userText(status: "active", isPending: true), userText(status: "blocked", isBlocked: true), userText(status: "invited"), userText(),
            #"{"id":"x","status":"asleep"}"#, #"{"id":"y"}"#
        ).items.map(\.state)
        #expect(states == [.pending, .blocked, .invited, .active, nil, nil])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct UserPageTests {
    private let put = "PUT /api/users/u-kim"
    private let delete = "DELETE /api/users/u-kim"
    private let reject = "DELETE /api/users/u-kim/reject"
    private let approve = "POST /api/users/u-kim/approve"
    private let invite = "POST /api/users/u-kim/invite"

    private func consequence(_ scene: UserScene, _ page: UserDetailModel, _ action: UserAction) async throws -> String {
        text(try #require(await page.warning(for: action, scene.session)).consequence)
    }

    @Test func thePageHasThePeersOfTheUser() async throws {
        let scene = try await UserScene()
        #expect(scene.page().peers?.map(\.name) == ["laptop"])
        #expect(scene.page("user-one").peers?.isEmpty == true)
    }

    @Test func anIDInPlaceOfAGroupIsExplained() async throws {
        let scene = try await UserScene()
        #expect(scene.page().groupsNote == nil)
        let groups = GroupStore(session: scene.session)
        let page = UserDetailModel(id: "u-kim", users: scene.users, peers: scene.peerStore, groups: groups, session: scene.session) { [] }
        scene.server.answer("GET /api/groups", 500)
        await groups.load()
        #expect(page.groupsNote.map(text) == "Carnelian could not read the groups, so it shows IDs in place of their names.")
        scene.show(meText, userText(groups: ["g-old"]))
        await scene.users.load()
        #expect(scene.page().groupsNote.map(text) == "Carnelian does not find every group in the list and shows an ID for it.")
    }

    /// Nothing is loaded then, and nothing fails.
    @Test func withoutTheRightToReadGroupsTheIDsAreExplained() async throws {
        let all = #""groups":{"create":true,"read":true,"update":true,"delete":true}"#
        #expect(userWithAllRights.contains(all))
        let scene = try await UserScene(user: userWithAllRights.replacing(all, with: #""groups":{"read":false}"#))
        #expect(scene.groups.list == nil && scene.groups.problem == nil)
        let note = "Your NetBird user is not allowed to see the groups, so Carnelian shows IDs in place of their names."
        #expect(scene.page().groupsNote.map(text) == note)
        let keys = SetupKeyStore(session: scene.session)
        scene.server.answer(SetupKeyScene.list, 200, "[\(keyText(groups: ["g-lab"]))]")
        await keys.load()
        #expect(SetupKeyModel(id: "k1", keys: keys, groups: scene.groups, session: scene.session).groupsNote.map(text) == note)
        // Without an ID there is nothing to explain.
        scene.show(meText, userText(groups: []))
        await scene.users.load()
        #expect(scene.page().groupsNote == nil)
    }

    @Test func thePageSaysWhatItDoesNotKnowAboutThePeers() async throws {
        let scene = try await UserScene()
        let none = "No peer belongs to this user.", old = "Carnelian could not load the peers again, so this may be out of date."
        #expect(scene.page().peerNotes.isEmpty)
        #expect(scene.page("user-one").peerNotes.map(text) == [none])
        scene.server.answer("GET /api/peers", 500)
        await scene.peerStore.load()
        #expect(scene.page().peerNotes.map(text) == [old])
        #expect(scene.page("user-one").peerNotes.map(text) == [none, old])
        scene.server.answer("GET /api/peers", 200, "[5]")
        await scene.peerStore.load()
        #expect(scene.page().peerNotes.map(text) == ["Carnelian could not fully read 1 peer, so it may belong to this user."])
        // Never read at all.
        let page = UserDetailModel(id: "u-kim", users: scene.users, peers: PeerStore(session: scene.session), groups: scene.groups, session: scene.session) { [] }
        #expect(page.peerNotes.map(text) == ["Carnelian could not read the peers."])
    }

    // MARK: Read-only mode

    /// The page and its stores stay when the mode changes, and only the view gets the changed session.
    @Test func anOpenPageFollowsReadOnlyMode() async throws {
        let scene = try await UserScene()
        let app = scene.peers.model, home = scene.peers.home
        try app.setReadOnly(true, for: home)
        let old = try scene.peers.session
        let (users, peers, groups) = (UserStore(session: old), PeerStore(session: old), GroupStore(session: old))
        let page = UserDetailModel(id: "u-kim", users: users, peers: peers, groups: groups, session: old) { [] }
        await page.refresh()
        #expect(await page.warning(for: .block, old) == nil)
        await page.edit(old)
        #expect(page.editing == nil)

        try app.setReadOnly(false, for: home)
        let new = try scene.peers.session
        #expect(await page.warning(for: .block, new) != nil)
        await page.edit(new)
        let form = try #require(page.editing)
        scene.server.answer(put, 200, userText(role: "auditor", groups: ["g-lab"]))
        form.role = "auditor"
        await form.save()
        #expect(form.report?.isDone == true)
        page.finishEditing()
        scene.show(meText, userText(isPending: true))
        await users.load()
        scene.server.answer(approve, 200, userText())
        await page.perform(.approve, new)
        #expect(scene.writes == [put, approve])

        // The view can still have the session from before the switch, and then the client says no.
        try app.setReadOnly(true, for: home)
        await page.perform(.approve, new)
        #expect(page.failure?.error == .readOnly)
        await page.perform(.approve, try scene.peers.session)
        #expect(await page.warning(for: .reject, try scene.peers.session) == nil)
        #expect(scene.writes.count == 2)
    }

    // MARK: Questions

    @Test func blockingNamesThePeers() async throws {
        let scene = try await UserScene()
        let warning = try #require(await scene.page().warning(for: .block, scene.session))
        #expect(text(warning.title) == "Block Kim?")
        #expect(text(warning.consequence) == "Kim will no longer be able to use this network.\n\n1 peer can no longer connect: laptop.\n\nAfter unblocking, someone has to sign in again on each peer of this user.")
        // Counted now, not when the page was opened.
        scene.peers.show(peerText("p2", name: "laptop", more: #","user_id":"u-kim""#), peerText("p3", name: "phone", more: #","user_id":"u-kim""#))
        #expect(try await consequence(scene, scene.page(), .block).contains("2 peers can no longer connect: laptop, phone."))
        scene.server.answer("GET /api/peers", 200, "[]")
        #expect(try await consequence(scene, scene.page(), .block) == "Kim will no longer be able to use this network.\n\nNo peer belongs to this user.")
        #expect(scene.writes.isEmpty)
    }

    @Test func deletingNamesThePeers() async throws {
        let scene = try await UserScene()
        let warning = try #require(await scene.page().warning(for: .delete, scene.session))
        #expect(text(warning.title) == "Delete the user “Kim”?")
        #expect(text(warning.consequence) == "Kim will no longer be able to use this network.\n\n1 peer is deleted too: laptop.\n\nIf the login of this person still works, the person may come back as a new user.")
        #expect(!text(warning.consequence).contains("never"))
        scene.show(meText, userText(isService: true))
        scene.server.answer("GET /api/peers", 200, "[]")
        #expect(try await consequence(scene, scene.page(), .delete) == "Kim will no longer be able to use this network. The access tokens of this user stop working.")
    }

    enum Gap: CaseIterable { case failed, forbidden, old, brokenEntry, noOwner }

    @Test(arguments: Gap.allCases, [UserAction.block, .delete]) func unknownPeersAreSaidToBeUnknown(_ gap: Gap, _ action: UserAction) async throws {
        let withoutPeers = #"{"id":"user-one","permissions":{"modules":{"users":{"create":true,"read":true,"update":true,"delete":true}}}}"#
        let scene = try await gap == .forbidden ? UserScene(user: withoutPeers) : UserScene()
        var page = scene.page()
        switch gap {
        case .failed:
            scene.server.answer("GET /api/peers", 500)
            page = UserDetailModel(id: "u-kim", users: scene.users, peers: PeerStore(session: scene.session), groups: scene.groups, session: scene.session) { [] }
        case .forbidden: break
        case .old: scene.server.answer("GET /api/peers", 500)
        case .brokenEntry: scene.server.answer("GET /api/peers", 200, "[5]")
        case .noOwner: scene.server.answer("GET /api/peers", 200, #"[{"id":"p"}]"#)
        }
        let says = try await consequence(scene, page, action)
        #expect(says.contains("so it does not know whether this device is one of them. If it is, you may lose the connection to this server."))
        switch gap {
        case .failed, .forbidden:
            #expect(says.contains("Carnelian could not read the peers, so it does not know how many"))
            #expect(!says.contains(/\d/))
        case .old:
            #expect(says.contains("1 peer"))
            #expect(says.contains("Carnelian could not load the peers again, so this may be out of date."))
        case .brokenEntry, .noOwner:
            #expect(!says.contains("No peer belongs"))
            #expect(says.contains("Carnelian could not fully read 1 peer, so it may belong to this user."))
        }
    }

    @Test func rejectingSaysThatTheUserIsDeleted() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(isPending: true, isBlocked: true))
        let warning = try #require(await scene.page().warning(for: .reject, scene.session))
        #expect(text(warning.title) == "Reject Kim?")
        #expect(text(warning.consequence) == "This deletes the user. If the login of this person still works, the person may come back and wait for approval again.")
    }

    @Test func unblockingSaysThatThePeersSignInAgain() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(status: "blocked", isBlocked: true))
        #expect(try await consequence(scene, scene.page(), .unblock) == "Kim can use this network again. Someone has to sign in on the peers of this user again before these can connect.")
    }

    @Test(arguments: [UserAction.block, .delete]) func theOwnDeviceWarns(_ action: UserAction) async throws {
        let scene = try await UserScene()
        #expect(try #require(await scene.page(ownAddresses: ["100.64.0.1"]).warning(for: action, scene.session)).selfLockout == nil)
        #expect(try #require(await scene.page(ownAddresses: ["100.64.0.2"]).warning(for: action, scene.session)).selfLockout.map(text)?.contains("the device you are using") == true)
    }

    /// Somebody else was faster. The page shows it.
    @Test func nobodyIsAskedAboutAnotherState() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        scene.show(meText, userText(status: "blocked", isBlocked: true))
        #expect(await page.warning(for: .block, scene.session) == nil)
        #expect(page.user?.state == .blocked)
        scene.show(meText, userText(isPending: true))
        #expect(await page.warning(for: .delete, scene.session) == nil)
        scene.show(meText)
        #expect(await page.warning(for: .delete, scene.session) == nil)
        #expect(page.user == nil)
    }

    // MARK: Doing it

    @Test(arguments: [true, false]) func blockingKeepsRoleAndGroups(_ isBlocked: Bool) async throws {
        let scene = try await UserScene()
        func shown(_ blocked: Bool, role: String = "user") -> String { userText(role: role, status: blocked ? "blocked" : "active", groups: ["g-lab"], isBlocked: blocked) }
        scene.show(meText, shown(!isBlocked))
        let page = scene.page()
        let warning = try #require(await page.warning(for: isBlocked ? .block : .unblock, scene.session))
        // Somebody gives them another role while the question is open.
        scene.show(meText, shown(!isBlocked, role: "auditor"))
        scene.server.answer(put, 200, shown(isBlocked, role: "auditor"))
        scene.show(meText, shown(isBlocked, role: "auditor"), onceSent: put)
        await warning.perform()
        #expect(try scene.body(put) == json(#"{"role":"auditor","auto_groups":["g-lab"],"is_blocked":\#(isBlocked)}"#))
        #expect(scene.writes.count == 1)
        #expect(page.user?.state == (isBlocked ? .blocked : .active))
        #expect(page.failure == nil && page.report == nil)
    }

    /// Whatever the server confirmed holds, even if the list cannot be loaded afterwards.
    @Test func aConfirmedBlockIsShownWithoutTheList() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        let warning = try #require(await page.warning(for: .block, scene.session))
        scene.server.answer(put, 200, userText(status: "blocked", groups: ["g-lab"], isBlocked: true))
        scene.server.answer("GET /api/users", 500, onceSent: put)
        await warning.perform()
        #expect(page.user?.state == .blocked)
        #expect(page.failure == nil)
        #expect(page.report.map(\.sentences)?.map(text) == ["Carnelian could not load the user again, so this page may show old values."])
        #expect(page.report.map { text($0.title) } == "The change was saved")
    }

    @Test func approvingLetsThemIn() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(isPending: true, isBlocked: true))
        await scene.users.load()
        let page = scene.page()
        scene.server.answer(approve, 200, userText())
        scene.show(meText, userText())
        await page.perform(.approve, scene.session)
        #expect(scene.writes == [approve])
        #expect(page.user?.state == .active)
        #expect(page.failure == nil)
        #expect(page.report == nil)
        // Not a second time.
        await page.perform(.approve, scene.session)
        #expect(scene.writes.count == 1)
    }

    @Test(arguments: [UserAction.reject, .delete]) func aDeletedUserLeavesTheList(_ action: UserAction) async throws {
        let scene = try await UserScene()
        if action == .reject { scene.show(meText, userText(isPending: true)) }
        let page = scene.page()
        let warning = try #require(await page.warning(for: action, scene.session))
        let line = action == .reject ? reject : delete
        scene.server.answer(line)
        scene.server.answer("GET /api/users", 500)
        let peers = scene.server.lines.count { $0 == "GET /api/peers" }
        await warning.perform()
        #expect(page.isDeleted)
        #expect(page.user == nil)
        #expect(scene.users.list?.items.map(\.id) == ["user-one"])
        #expect(scene.writes == [line])
        // Their peers go too.
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == peers + 1)
    }

    /// Their login still works, and the server gives them the same ID again.
    @Test func aDeletedUserCanComeBack() async throws {
        let scene = try await UserScene()
        let warning = try #require(await scene.page().warning(for: .delete, scene.session))
        scene.server.answer(delete)
        scene.show(meText)
        await warning.perform()
        #expect(scene.users.list?.items.map(\.id) == ["user-one"])
        scene.show(meText, userText(status: "blocked", isPending: true, isBlocked: true))
        await scene.users.load()
        #expect(scene.page().user?.state == .pending)
        #expect(NeedsAttention.waiting(scene.users.list?.items ?? []).count == 1)
    }

    @Test func aRefusalShowsTheReason() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        scene.server.answer(delete, 422, #"{"message":"no"}"#)
        await (try #require(await page.warning(for: .delete, scene.session))).perform()
        #expect(page.failure == UserFailure(action: .delete, error: .rejected(message: "no"), isListed: true))
        #expect(try text(#require(page.failure).title) == "The user was not deleted")
        #expect(try text(#require(page.failure).reason) == "The server gave this reason:")
        #expect(page.failure?.quote == "“no”")
        #expect(!page.isDeleted)
        #expect(page.noticeCount == 1)
        // The next question clears it, and so does every new list.
        _ = await page.warning(for: .delete, scene.session)
        #expect(page.failure == nil)
    }

    enum Doubt: CaseIterable { case lost, failure, gone, refused }

    /// After each of these it may have worked. What the list has now decides.
    @Test(arguments: Doubt.allCases, [UserAction.approve, .reject, .block, .delete]) func theListDecidesWhatHappened(_ doubt: Doubt, _ action: UserAction) async throws {
        for hasWorked in [true, false] {
            let scene = try await UserScene()
            let isWaiting = action == .approve || action == .reject
            let before = userText(isPending: isWaiting)
            scene.show(meText, before)
            await scene.users.load()
            let page = scene.page()
            let line = switch action {
            case .approve: approve
            case .reject: reject
            case .block: put
            default: delete
            }
            let run: () async -> Void = action == .approve ? { await page.perform(.approve, scene.session) } : try #require(await page.warning(for: action, scene.session)).perform
            switch doubt {
            case .lost: scene.server.fail(line, URLError(.networkConnectionLost))
            case .failure: scene.server.answer(line, 500)
            case .gone: scene.server.answer(line, 404)
            case .refused: scene.server.answer(line, 422, #"{"message":"user is not pending approval"}"#)
            }
            if hasWorked {
                switch action {
                case .approve: scene.show(meText, userText(), onceSent: line)
                case .block: scene.show(meText, userText(status: "blocked", isBlocked: true), onceSent: line)
                default: scene.show(meText, onceSent: line)
                }
            }
            await run()
            let note = Comment(rawValue: "\(doubt) \(action) \(hasWorked)")
            #expect(page.isDeleted == (hasWorked && (action == .reject || action == .delete)), note)
            if hasWorked {
                #expect(page.failure == nil && page.report == nil, note)
            } else {
                // Somebody who was rejected and came back at once waits again and looks the same.
                let isUnclear = doubt == .lost || doubt == .failure && action == .reject
                #expect((page.report?.result == .unknown) == isUnclear, note)
                #expect((page.failure != nil) == !isUnclear, note)
            }
            #expect(scene.writes.count == 1)
        }
    }

    /// Only a deletion makes somebody wait who was in already.
    @Test func aDeletedUserWhoIsBackWasDeleted() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        let warning = try #require(await page.warning(for: .delete, scene.session))
        scene.server.answer(delete, 500)
        scene.show(meText, userText(status: "blocked", isPending: true, isBlocked: true), onceSent: delete)
        await warning.perform()
        #expect(page.isDeleted)
        #expect(page.failure == nil && page.report == nil)
    }

    /// The server gives them the same ID again, so they look as if nobody had rejected them.
    @Test func aRejectedUserWhoIsBackIsNotCalledRefused() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(isPending: true))
        let page = scene.page()
        let warning = try #require(await page.warning(for: .reject, scene.session))
        scene.server.answer(reject, 500)
        await warning.perform()
        #expect(page.failure == nil)
        #expect(page.report == UserSaveReport(result: .unknown, isReloaded: true))
        // Approved by somebody else meanwhile, so they were not deleted.
        scene.show(meText, userText(), onceSent: reject)
        scene.show(meText, userText(isPending: true))
        let second = try #require(await page.warning(for: .reject, scene.session))
        scene.show(meText, userText())
        await second.perform()
        #expect(page.failure?.error == .serverFailure(status: 500))
    }

    /// The button is gone after the tap then.
    @Test func aTapThatCameTooLateIsSaid() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        #expect(page.tooLate(isOffered: true) == nil)
        scene.show(meText, userText(isPending: true))
        await page.edit(scene.session)
        #expect(page.editing == nil)
        #expect(!page.offersEditing(scene.session))
        #expect(page.tooLate(isOffered: false).map(text) == "This user has changed meanwhile. The page shows the current state.")
        scene.show(meText)
        await page.edit(scene.session)
        #expect(page.tooLate(isOffered: false).map(text) == "This user is gone")
        scene.show(meText, "5")
        await page.edit(scene.session)
        #expect(page.tooLate(isOffered: false).map(text) == "Carnelian does not find this user")
        scene.peers.model.lock()
        #expect(page.tooLate(isOffered: false) == nil)
    }

    /// Without the list nobody knows, so "was not deleted" would be a guess.
    @Test(arguments: [true, false], [UserAction.approve, .block, .delete]) func aFailureWithoutTheListIsUnknown(_ isLost: Bool, _ action: UserAction) async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(isPending: action == .approve))
        await scene.users.load()
        let page = scene.page()
        let line = action == .approve ? approve : action == .block ? put : delete
        let run: () async -> Void = action == .approve ? { await page.perform(.approve, scene.session) } : try #require(await page.warning(for: action, scene.session)).perform
        if isLost { scene.server.fail(line, URLError(.networkConnectionLost)) } else { scene.server.answer(line, 500) }
        scene.server.answer("GET /api/users", 500, onceSent: line)
        await run()
        #expect(!page.isDeleted)
        #expect(page.failure == nil)
        #expect(page.report == UserSaveReport(result: .unknown, isReloaded: false))
    }

    /// Without `pending_approval` the list does not tell whether the approval arrived.
    @Test func anApprovalWithoutTheFieldIsUnknown() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(isPending: true))
        await scene.users.load()
        let page = scene.page()
        scene.server.fail(approve, URLError(.networkConnectionLost))
        scene.show(meText, userText().replacing(#""pending_approval":false,"#, with: ""), onceSent: approve)
        await page.perform(.approve, scene.session)
        #expect(page.user?.isPending == nil)
        #expect(page.report == UserSaveReport(result: .unknown, isReloaded: true))
        #expect(!page.offers(.approve, scene.session) && !page.offers(.reject, scene.session))
    }

    /// They may be the entry that could not be read.
    @Test func aListWithABrokenEntryDoesNotSayThatTheUserIsGone() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        let warning = try #require(await page.warning(for: .delete, scene.session))
        scene.server.fail(delete, URLError(.networkConnectionLost))
        scene.show(meText, "5")
        await warning.perform()
        #expect(!page.isDeleted)
    }

    @Test func aChangeThatWasNeverSentSaysSo() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        let warning = try #require(await page.warning(for: .delete, scene.session))
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        await warning.perform()
        #expect(page.failure?.error == .readOnly)
        #expect(scene.writes.isEmpty)
    }

    /// Between the question and the answer they deleted themselves and came back.
    @Test func aUserWhoWaitsByNowIsNotUnblocked() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(status: "blocked", isBlocked: true))
        let page = scene.page()
        let warning = try #require(await page.warning(for: .unblock, scene.session))
        scene.show(meText, userText(status: "blocked", isPending: true, isBlocked: true))
        await warning.perform()
        #expect(scene.writes.isEmpty)
        #expect(page.user?.state == .pending)
        #expect(page.failure?.error == .unexpectedResponse)
        #expect(try text(#require(page.failure).reason).hasSuffix("Someone else may have changed this user meanwhile."))
    }

    // MARK: Resending

    @Test func resendingDependsOnTheLogin() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(status: "invited"))
        let page = scene.page()
        // Nobody has looked yet.
        await scene.users.load()
        #expect(!page.offers(.resend, scene.session))
        await page.refresh()
        #expect(page.offers(.resend, scene.session))
        scene.account(builtInLogin: true)
        await page.refresh()
        #expect(!page.offers(.resend, scene.session))
        // Unreadable by now, so the server decides.
        scene.server.answer("GET /api/accounts", 500)
        await page.refresh()
        #expect(page.offers(.resend, scene.session))
        scene.show(meText, userText())
        await page.refresh()
        #expect(!page.offers(.resend, scene.session))
    }

    @Test func aSentInvitationIsSaid() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(status: "invited"))
        let page = scene.page()
        await page.refresh()
        scene.server.answer(invite)
        await page.perform(.resend, scene.session)
        #expect(scene.writes == [invite])
        #expect(page.report.map { text($0.title) } == "Invitation sent again")
        #expect(page.failure == nil)
        await scene.users.load()
        #expect(page.report == nil)
    }

    @Test(arguments: [true, false]) func aLostAnswerDoesNotSayThatNothingWasSent(_ isLost: Bool) async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(status: "invited"))
        let page = scene.page()
        await page.refresh()
        if isLost { scene.server.fail(invite, URLError(.networkConnectionLost)) } else { scene.server.answer(invite, 500) }
        await page.perform(.resend, scene.session)
        #expect(page.failure == nil)
        #expect(page.report.map(\.sentences)?.map(text) == ["The server did not confirm it, so the invitation may have been sent again or not."])
    }

    /// The built-in login answers 404, although the user exists.
    @Test func aMissingAccountIsNotAMissingUser() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(status: "invited"))
        let page = scene.page()
        await page.refresh()
        let loads = scene.server.lines.count { $0 == "GET /api/users" }
        scene.server.answer(invite, 404, #"{"message":"user account u-kim doesn't exist"}"#)
        await page.perform(.resend, scene.session)
        #expect(scene.server.lines.count { $0 == "GET /api/users" } == loads + 1)
        #expect(page.user != nil)
        #expect(!page.isDeleted)
        let failure = try #require(page.failure)
        #expect(text(failure.title) == "The invitation was not sent")
        #expect(text(failure.reason).contains("still in the list"))
        #expect(!text(failure.reason).contains("deleted"))
        // Without a fresh list nobody can say that.
        scene.server.answer("GET /api/users", 500)
        await page.perform(.resend, scene.session)
        #expect(page.failure.map { text($0.reason) }?.contains("still in the list") == false)
    }

    // MARK: Locks

    enum Way: CaseIterable { case saved, blocked, approved, resent, rejected, deleted }

    /// One text for everything that changes a user, so it has to be true for each of them. An invitation changes nobody and has its own.
    @Test(arguments: Way.allCases, [true, false]) func noteAfterALock(_ way: Way, _ isDone: Bool) async throws {
        let scene = try await UserScene()
        let status = way == .resent ? "invited" : "active"
        scene.show(meText, userText(status: status, groups: ["g-lab"], isPending: way == .approved || way == .rejected))
        await scene.users.load()
        let page = scene.page()
        await page.refresh()
        let line = switch way {
        case .saved, .blocked: put
        case .approved: approve
        case .resent: invite
        case .rejected: reject
        case .deleted: delete
        }
        scene.server.answer(line, isDone ? 200 : 500, userText(role: way == .saved ? "auditor" : "user", groups: ["g-lab"], isBlocked: way == .blocked))
        let gate = Gate()
        gate.close()
        scene.server.hold(line, at: gate)
        let run: () async -> Void
        switch way {
        case .saved:
            await page.edit(scene.session)
            let form = try #require(page.editing)
            form.role = "auditor"
            run = form.save
        case .blocked: run = try #require(await page.warning(for: .block, scene.session)).perform
        case .approved: run = { await page.perform(.approve, scene.session) }
        case .resent: run = { await page.perform(.resend, scene.session) }
        case .rejected: run = try #require(await page.warning(for: .reject, scene.session)).perform
        case .deleted: run = try #require(await page.warning(for: .delete, scene.session)).perform
        }
        let change = Task { await run() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await change.value
        let note = try #require(scene.peers.app.changes.note)
        #expect(note == ConfirmedChanges.Note(change: way == .rejected || way == .deleted ? .userDeletion : way == .resent ? .invitation : .user, isDone: isDone))
        let view = ChangeNoteView(note: note)
        if note.change == .invitation {
            #expect(text(view.title) == (isDone ? "Invitation sent again" : "Sending the invitation was interrupted"))
            #expect(text(view.text).hasSuffix(isDone ? "The server says that it sent the invitation again." : "The invitation may have been sent again or not."))
            return
        }
        guard note.change == .user else { return }
        #expect(text(view.title) == (isDone ? "The change to the user worked" : "A change was interrupted"))
        #expect(text(view.text).contains(isDone ? "Your change to a user worked." : "Your change to a user may have worked or not."))
        #expect(!text(view.text).contains("saved"))
    }

    @Test func nobodyIsAskedAfterTheSession() async throws {
        let scene = try await UserScene()
        let page = scene.page()
        scene.peers.model.lock()
        #expect(await page.warning(for: .delete, scene.session) == nil)
        await page.edit(scene.session)
        #expect(page.editing == nil)
        #expect(!page.isPreparing)
    }

    /// A lock takes the view away with the form open. The data of the session must not stay in memory.
    @Test func thePageAndItsFormAreReleased() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/users", 200, "[\(meText),\(userText())]")
        weak var page: UserDetailModel?
        weak var form: UserEditModel?
        weak var store: UserStore?
        func open() async throws {
            let session = try scene.session
            let users = UserStore(session: session)
            await users.load()
            let opened = UserDetailModel(id: "u-kim", users: users, peers: PeerStore(session: session), groups: GroupStore(session: session), session: session)
            await opened.refresh()
            await opened.edit(session)
            (page, form, store) = (opened, opened.editing, users)
            #expect(form != nil)
        }
        try await open()
        scene.model.lock()
        #expect(page == nil)
        #expect(form == nil)
        #expect(store == nil)
    }
}
