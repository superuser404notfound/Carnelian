import Foundation
import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct UserEditTests {
    private let put = "PUT /api/users/u-kim"

    /// Kim, still in the group lab.
    private func kim(_ role: String, _ groups: [String] = ["g-lab"]) -> String { userText(role: role, groups: groups) }

    // MARK: Questions

    @Test func aLowerRoleAsks() async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("admin"))
        let (form, _) = try await scene.form()
        for role in ["network_admin", "auditor", "user"] {
            form.role = role
            let warning = try #require(form.warning())
            #expect(text(warning.title) == "Save the changes to the user “Kim”?")
            #expect(text(warning.consequence) == "The role changes from Admin to \(text(UserRole.title(role))), so this user may be able to see and change less in NetBird than before.")
        }
        form.role = "admin"
        #expect(form.warning() == nil)
        #expect(!form.canSave)
    }

    @Test func aHigherRoleDoesNotAsk() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        form.role = "admin"
        form.autoGroupIDs = ["g-lab", "g-servers"]
        #expect(form.warning() == nil)
        #expect(form.canSave)
    }

    @Test func givingAwayOwnershipAsks() async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("admin"))
        let (form, _) = try await scene.form()
        #expect(form.roles.first == "owner")
        form.role = "owner"
        #expect(text(try #require(form.warning()).consequence) == "Kim becomes the Owner of this network, and you become an Admin. Only the new Owner can give the role back to you.")
        #expect(scene.writes.isEmpty)
    }

    enum Setting: CaseIterable { case moves, stays, unreadable, forbidden }
    private let lost = "lose the access that policies give them only through these groups. After that they may be unable to reach any other peer."
    private var lostOne: String { lost.replacing("these groups", with: "this group") }

    @Test(arguments: Setting.allCases) func removingGroupsAsks(_ setting: Setting) async throws {
        let scene = try await UserScene(readsAccount: setting != .forbidden)
        scene.account(movesPeers: setting == .moves)
        if setting == .unreadable { scene.server.answer("GET /api/accounts", 500) }
        let (form, _) = try await scene.form()
        #expect(scene.server.lines.contains("GET /api/accounts") == (setting != .forbidden))
        form.autoGroupIDs = ["g-servers"]
        let end = switch setting {
        case .moves: "The peers this user already has leave this group too.\n\nThese peers \(lostOne)"
        case .stays: "The peers this user already has stay in this group."
        case .unreadable, .forbidden: "The peers this user already has may leave this group too. Carnelian could not read the network setting that decides this.\n\nIf these peers leave, they \(lostOne)"
        }
        #expect(text(try #require(form.warning()).consequence) == "New peers of this user no longer join 1 group: lab.\n\n\(end)")
        // More than one.
        scene.show(meText, kim("user", ["g-lab", "g-servers"]))
        let (other, _) = try await scene.form()
        other.autoGroupIDs = []
        #expect(text(try #require(other.warning()).consequence) == "New peers of this user no longer join 2 groups: lab, servers.\n\n\(end.replacing("this group", with: "these groups"))")
        // Nobody stays or leaves without a peer.
        scene.server.answer("GET /api/peers", 200, "[]")
        let (bare, _) = try await scene.form()
        bare.autoGroupIDs = ["g-servers"]
        #expect(text(try #require(bare.warning()).consequence) == "New peers of this user no longer join 1 group: lab.")
        form.autoGroupIDs = ["g-lab", "g-servers"]
        #expect(form.warning() == nil)
    }

    // MARK: What the form offers

    @Test func anUnknownRoleStays() async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("king"))
        let (form, _) = try await scene.form()
        #expect(form.roles == ["king", "owner", "admin", "network_admin", "auditor", "user"])
        #expect(!form.hasChanges)
        scene.server.answer(put, 200, kim("king", ["g-lab", "g-servers"]))
        form.autoGroupIDs = ["g-lab", "g-servers"]
        await form.save()
        #expect(try scene.body(put) == json(#"{"role":"king","auto_groups":["g-lab","g-servers"],"is_blocked":false}"#))
        #expect(form.report?.isDone == true)
    }

    @Test func theOwnRoleIsNotOffered() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form("user-one")
        #expect(form.roles.isEmpty)
        #expect(form.isOwnUser)
        form.role = "user"
        #expect(!form.hasChanges)
        // Without the own entry nobody knows whether it is the own role.
        scene.show(userText(groups: ["g-lab"]))
        #expect(try await scene.form().0.roles.isEmpty)
        #expect(try await !scene.form().0.isOwnUser)
    }

    /// The server would refuse All, so nobody can choose it. What is there already stays.
    @Test func allAndUnknownGroupsStay() async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("user", ["g-All", "g-lab", "g-old"]))
        let (form, _) = try await scene.form()
        #expect(form.groups?.map(\.id) == ["g-lab", "g-servers"])
        #expect(form.keepsAll)
        #expect(form.unknownGroupCount == 1)
        // A conflict can show it.
        #expect(form.groupNames(["g-All", "g-lab", "g-old"]) == ["All", "g-old", "lab"])
        scene.server.answer(put, 200, kim("user", ["g-All", "g-servers", "g-old"]))
        form.autoGroupIDs.subtract(["g-lab"])
        form.autoGroupIDs.insert("g-servers")
        await form.save()
        #expect(try scene.body(put)["auto_groups"] == .array(["g-All", "g-old", "g-servers"].map(JSONValue.string)))
    }

    @Test func withoutTheGroupsOnlyTheRoleCanBeChanged() async throws {
        let scene = try await UserScene()
        scene.server.answer("GET /api/groups", 500)
        let (form, _) = try await scene.form()
        #expect(form.groups == nil)
        #expect(form.groupsProblem == .serverFailure(status: 500))
        // The role can still be changed, and the groups go back as they are.
        scene.server.answer(put, 200, kim("auditor"))
        form.role = "auditor"
        await form.save()
        #expect(try scene.body(put)["auto_groups"] == .array([.string("g-lab")]))
    }

    @Test func aWaitingUserHasNoForm() async throws {
        let scene = try await UserScene()
        scene.show(meText, userText(isPending: true))
        let page = scene.page()
        await page.edit(scene.session)
        #expect(page.editing == nil)
    }

    /// One sheet at a time: tokens or the password would take the place of the form that is on its way.
    @Test func nothingElseOpensWhileTheFormGetsReady() async throws {
        let scene = try await UserScene(), page = scene.page(), gate = Gate()
        #expect(page.opensOtherSheets)
        gate.close()
        scene.server.hold("GET /api/users", at: gate)
        let start = Task { await page.edit(scene.session) }
        await gate.waitForArrival()
        #expect(page.isPreparing)
        #expect(!page.opensOtherSheets)
        gate.open()
        await start.value
        #expect(page.editing != nil)
        #expect(!page.opensOtherSheets)
        page.finishEditing()
        #expect(page.opensOtherSheets)
    }

    // MARK: Groups the server refuses

    /// Kim with a good group, the group All and one that was deleted.
    private func badForm(_ scene: UserScene) async throws -> UserEditModel {
        scene.show(meText, kim("user", ["g-All", "g-lab", "g-old"]))
        return try await scene.form().0
    }

    @Test func badGroupsCanBeRemoved() async throws {
        let scene = try await UserScene()
        let form = try await badForm(scene)
        #expect(form.badGroupIDs == ["g-All", "g-old"])
        #expect(!form.removesBadGroups)
        form.removesBadGroups = true
        // The choice stays, so it can be taken back, and so does what stands above it.
        #expect(form.badGroupIDs == ["g-All", "g-old"])
        #expect(form.badGroupNames == ["All", "g-old"] && form.showsBadGroupID)
        #expect(form.keepsAll)
        #expect(form.unknownGroupCount == 1)
        form.removesBadGroups = false
        #expect(!form.hasChanges)
        form.removesBadGroups = true
        scene.server.answer(put, 200, kim("user"))
        await (try #require(form.warning())).perform()
        #expect(try scene.body(put) == json(#"{"role":"user","auto_groups":["g-lab"],"is_blocked":false}"#))
        #expect(form.report?.isDone == true)
    }

    @Test func badGroupsStayWithoutTheChoice() async throws {
        let scene = try await UserScene()
        let form = try await badForm(scene)
        #expect(!form.badGroupIDs.isEmpty)
        form.autoGroupIDs.insert("g-servers")
        form.role = "admin"
        #expect(form.warning() == nil)
        scene.server.answer(put, 422, #"{"message":"can't add all group to the user"}"#)
        await form.save()
        #expect(try scene.body(put)["auto_groups"] == .array(["g-All", "g-lab", "g-old", "g-servers"].map(JSONValue.string)))
        #expect(form.saved == .nothing)
        // Only good groups, so there is nothing to choose.
        scene.show(meText, kim("user"))
        #expect(try await scene.form().0.badGroupIDs.isEmpty)
    }

    /// An ID that is not in the list may be the group that could not be read.
    @Test(arguments: [true, false]) func aBrokenGroupListOffersNoRemoval(_ isLoaded: Bool) async throws {
        let scene = try await UserScene()
        #expect(try await !badForm(scene).badGroupIDs.isEmpty)
        if isLoaded {
            scene.server.answer("GET /api/groups", 200, #"[{"id":"g-All","name":"All"},{"id":"g-lab","name":"lab"},{"name":"broken"}]"#)
        } else {
            scene.server.answer("GET /api/groups", 500)
        }
        let form = try await badForm(scene)
        #expect((form.groups != nil) == isLoaded)
        #expect(form.badGroupIDs.isEmpty)
        #expect(form.unknownGroupCount == (isLoaded ? 1 : 0))
        form.removesBadGroups = true
        #expect(!form.removesBadGroups)
        #expect(!form.hasChanges)
    }

    /// With the setting on, the peers of the user leave All too. Measured on NetBird 0.86.0.
    @Test(arguments: Setting.allCases) func removingAllAsksAndNamesThePeers(_ setting: Setting) async throws {
        let scene = try await UserScene(readsAccount: setting != .forbidden)
        scene.account(movesPeers: setting == .moves)
        if setting == .unreadable { scene.server.answer("GET /api/accounts", 500) }
        scene.show(meText, kim("user", ["g-All", "g-lab"]))
        let (form, _) = try await scene.form()
        form.removesBadGroups = true
        let end = switch setting {
        case .moves: "The peers this user already has leave the group All.\n\nThese peers \(lost.replacing("these groups", with: "this group"))"
        case .stays: "The peers this user already has stay in the group All."
        case .unreadable, .forbidden: "The peers this user already has may leave the group All. Carnelian could not read the network setting that decides this.\n\nIf these peers leave, they \(lost.replacing("these groups", with: "this group"))"
        }
        // The server puts every new peer into All, whatever the user has.
        let all = "The group All is taken off this user’s auto-assigned groups. New peers still join All by themselves."
        #expect(text(try #require(form.warning()).consequence) == "\(all)\n\n\(end)")
        form.autoGroupIDs = []
        let both = text(try #require(form.warning()).consequence)
        #expect(both.hasPrefix("New peers of this user no longer join 1 group: lab.\n\n\(all)\n\nThe peers this user already has"))
        #expect(both.contains("these groups") && !both.contains("this group"))
        #expect(scene.writes.isEmpty)
    }

    /// Nobody joins or leaves a group that is gone.
    @Test func groupsThatAreGoneAreOnlyTakenOff() async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("user", ["g-lab", "g-old"]))
        let (form, _) = try await scene.form(ownAddresses: ["100.64.0.2"])
        form.removesBadGroups = true
        var warning = try #require(form.warning())
        #expect(text(warning.consequence) == "1 group that no longer exists is taken off this user.")
        #expect(warning.selfLockout == nil)
        form.autoGroupIDs = []
        warning = try #require(form.warning())
        #expect(text(warning.consequence) == "New peers of this user no longer join 1 group: lab.\n\nThe peers this user already has leave this group too.\n\nThese peers \(lostOne)\n\n1 group that no longer exists is taken off this user.")
        scene.show(meText, kim("user", ["g-old", "g-older"]))
        let (other, _) = try await scene.form()
        other.removesBadGroups = true
        #expect(text(try #require(other.warning()).consequence) == "2 groups that no longer exist are taken off this user.")
    }

    /// The laptop of Kim is this device, and the groups can be what lets it reach the server.
    @Test(arguments: Setting.allCases, ["g-lab", "g-All"]) func removingGroupsFromThisDeviceWarns(_ setting: Setting, _ group: String) async throws {
        let scene = try await UserScene(readsAccount: setting != .forbidden)
        scene.account(movesPeers: setting == .moves)
        if setting == .unreadable { scene.server.answer("GET /api/accounts", 500) }
        scene.show(meText, kim("admin", [group]))
        for (addresses, isHere) in [(["100.64.0.2"], true), ([], false)] as [(Set<String>, Bool)] {
            let (form, _) = try await scene.form(ownAddresses: addresses)
            form.autoGroupIDs = []
            let warning = try #require(form.warning())
            #expect(warning.selfLockout.map(text) == (isHere && setting != .stays ? text(PeerQuestions.lockoutOfOne) : nil))
            // The role alone moves no peer.
            form.autoGroupIDs = [group]
            form.role = "user"
            #expect(try #require(form.warning()).selfLockout == nil)
        }
    }

    private let unsure = "Carnelian could not fully read the peers of this user, so it does not know whether this device is one of them. If it is, you may lose the connection to this server."

    private func warning(_ scene: UserScene, _ peers: PeerStore, _ addresses: Set<String> = [], change: (UserEditModel) -> Void = { $0.autoGroupIDs = [] }) async throws -> ChangeWarning {
        let page = UserDetailModel(id: "u-kim", users: scene.users, peers: peers, groups: scene.groups, session: scene.session) { addresses }
        await page.edit(scene.session)
        let form = try #require(page.editing)
        change(form)
        return try #require(form.warning())
    }

    /// Without the peers nobody knows whether this device is one of them.
    @Test(arguments: [500, 403], [true, false]) func unreadPeersMayHaveThisDevice(_ status: Int, _ wasRead: Bool) async throws {
        let scene = try await UserScene(), peers = wasRead ? scene.peerStore : PeerStore(session: scene.session)
        scene.show(meText, kim("admin", ["g-All", "g-old"]))
        scene.server.answer("GET /api/peers", status)
        let asked = try await warning(scene, peers)
        #expect(text(asked.consequence).contains(unsure))
        #expect(asked.selfLockout == nil)
        // An old list that has the device says enough.
        let known = try await warning(scene, peers, ["100.64.0.2"])
        #expect(text(known.consequence).contains(unsure) != wasRead)
        #expect(known.selfLockout.map(text) == (wasRead ? text(PeerQuestions.lockoutOfOne) : nil))
        // Neither a group that is gone nor a role moves a peer.
        #expect(try await !text(warning(scene, peers) { $0.autoGroupIDs = ["g-All"] }.consequence).contains(unsure))
        #expect(try await !text(warning(scene, peers) { $0.role = "user" }.consequence).contains(unsure))
        scene.server.answer("GET /api/accounts", 500)
        #expect(try await text(warning(scene, peers).consequence).contains(unsure))
        scene.account(movesPeers: false)
        #expect(try await !text(warning(scene, peers).consequence).contains(unsure))
    }

    /// A peer that cannot be read, or one whose user cannot, may be this device.
    @Test(arguments: [("[]", false), (#"[{"id":"p9","name":"box","user_id":""}]"#, false), ("[5]", true), (#"[{"id":"p9","name":"box"}]"#, true)])
    func onlyAWholeListOfPeersSettlesIt(_ list: String, _ isUnsure: Bool) async throws {
        let scene = try await UserScene()
        scene.server.answer("GET /api/peers", 200, list)
        let asked = try await warning(scene, scene.peerStore, ["100.64.0.9"])
        #expect(text(asked.consequence).contains(unsure) == isUnsure)
        #expect(asked.selfLockout == nil)
    }

    /// The list of groups is from when the form opened, so it cannot tell that a newer one is gone.
    @Test(arguments: [true, false]) func aGroupFromAConflictIsNotRefused(_ keepsOwn: Bool) async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("user", ["g-lab", "g-old"]))
        let (form, _) = try await scene.form()
        #expect(form.badGroupIDs == ["g-old"])
        // A colleague makes "vpn" and gives it to Kim.
        scene.show(meText, kim("user", ["g-lab", "g-old", "g-vpn"]))
        form.autoGroupIDs = ["g-lab", "g-old", "g-servers"]
        await form.save()
        #expect(form.conflicts.map(\.field) == ["auto_groups"])
        form.keepsOwn = ["auto_groups": keepsOwn]
        form.resolve()
        #expect(form.badGroupIDs == ["g-old"])
        if keepsOwn {
            // It exists, so taking it away is more than taking off a dead one.
            #expect(text(try #require(form.warning()).consequence).hasPrefix("New peers of this user no longer join 1 group: g-vpn."))
        } else {
            // The server takes that one, so the notice names as many as the switch.
            #expect(form.unknownGroupCount == 1)
            form.removesBadGroups = true
            #expect(form.unknownGroupCount == 1)
            #expect(form.autoGroupIDs == ["g-lab", "g-vpn"])
        }
    }

    /// Somebody else took the bad ones away, and the user kept the own choice with them. The server would refuse every save.
    @Test func aBadGroupKeptInAConflictCanBeRemoved() async throws {
        let scene = try await UserScene()
        let form = try await badForm(scene)
        form.autoGroupIDs.insert("g-servers")
        scene.show(meText, kim("user"))
        await form.save()
        #expect(form.conflicts.map(\.field) == ["auto_groups"])
        form.keepsOwn = ["auto_groups": true]
        form.resolve()
        #expect(form.badGroupIDs == ["g-All", "g-old"] && !form.removesBadGroups)
        form.removesBadGroups = true
        // The server does not have them either, so nothing is left to say.
        #expect(form.badGroupIDs.isEmpty && form.unknownGroupCount == 0 && !form.keepsAll && form.autoGroupIDs == ["g-lab", "g-servers"])
        scene.server.answer(put, 200, kim("user", ["g-lab", "g-servers"]))
        await form.save()
        #expect(form.report?.isDone == true)
    }

    // MARK: Saving

    @Test func savingLoadsUsersAndPeersAgain() async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 200, kim("auditor"))
        form.role = "auditor"
        let before = scene.server.lines.count { $0 == "GET /api/peers" }
        await form.save()
        #expect(form.report == UserSaveReport(result: .saved, isReloaded: true))
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == before + 1)
        page.finishEditing()
        #expect(page.report == nil)
        await form.save()
        #expect(scene.writes.count == 1)
    }

    @Test func aRefusalKeepsTheForm() async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 422, #"{"message":"invalid user role"}"#)
        form.role = "auditor"
        for attempt in 1...2 {
            await form.save()
            #expect(form.problem == .rejected(message: "invalid user role"))
            #expect(form.saved == .nothing)
            #expect(text(form.noticeTitle) == "Nothing was saved")
            #expect(form.report == nil)
            #expect(form.canSave)
            #expect((form.attemptCount, form.noticeCount) == (attempt, attempt))
        }
        page.finishEditing()
        #expect(page.report == nil)
    }

    /// `save` loads the user before it writes. If that fails, nothing was changed.
    @Test func aFailedLookBeforeTheWriteSavedNothing() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        scene.server.answer("GET /api/users", 500)
        form.role = "auditor"
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.saved == .nothing)
        #expect(form.problem == .serverFailure(status: 500))
    }

    /// The server can fail after it saved.
    @Test func aFailureThatSavedEverythingEndsTheForm() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        scene.server.answer(put, 500)
        scene.show(meText, kim("auditor"), onceSent: put)
        form.role = "auditor"
        await form.save()
        #expect(form.report?.isDone == true)
        #expect(form.problem == nil)
    }

    @Test(arguments: [true, false]) func aLostAnswerIsNotCalledSaved(_ isReloaded: Bool) async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        scene.server.fail(put, URLError(.networkConnectionLost))
        if !isReloaded { scene.server.answer("GET /api/users", 500, onceSent: put) }
        form.role = "auditor"
        await form.save()
        #expect(form.report?.isDone == false)
        page.finishEditing()
        let report = try #require(page.report)
        #expect(report == UserSaveReport(result: .unknown, isReloaded: isReloaded))
        #expect(report.sentences.map(text).contains { $0.contains("old values") } == !isReloaded)
        #expect(!report.sentences.map(text).joined().contains("saved"))
        #expect(scene.writes.count == 1)
        guard !isReloaded else { return }
        // No form with values that may be old.
        await page.edit(scene.session)
        #expect(page.editing == nil)
        #expect(page.report != nil)
        scene.show(meText, kim("auditor"))
        await page.edit(scene.session)
        #expect(page.editing?.role == "auditor")
        #expect(page.report == nil)
    }

    /// Refused, and then the list is away. Nobody has seen what the server has.
    private func saveIntoTheUnknown(_ scene: UserScene, _ form: UserEditModel, _ change: (UserEditModel) -> Void) async {
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        scene.server.answer("GET /api/users", 500, onceSent: put)
        change(form)
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The change may not have been saved completely.")
    }

    /// The first role was saved after all, the second one was not. What is on the server has to be said, also after Cancel.
    @Test(arguments: [true, false]) func anEarlierSaveIsNotForgotten(_ isListBack: Bool) async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "auditor" }

        scene.show(meText, kim("auditor"))
        scene.server.fail(put, URLError(.cannotConnectToHost))
        if !isListBack { scene.server.answer("GET /api/users", 500, onceSent: put) }
        form.role = "admin"
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(form.problem == .unreachable)
        #expect(text(form.noticeTitle) == "Only some of your changes were saved")

        page.finishEditing()
        let report = try #require(page.report)
        #expect(report == UserSaveReport(result: .inPart, isReloaded: isListBack))
        #expect(report.sentences.map(text).contains { $0.contains("old values") } == !isListBack)
    }

    /// Saved, taken back without a clear answer, and then an attempt that never arrives.
    @Test func aRoleThatWasTakenBackDoesNotStayOnThePage() async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "auditor" }
        // Found out, but the new groups are refused.
        scene.show(meText, kim("auditor"))
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        form.autoGroupIDs = ["g-lab", "g-servers"]
        await form.save()
        #expect(form.saved == .some)
        #expect(page.user?.role == "auditor")

        await saveIntoTheUnknown(scene, form) {
            $0.role = "user"
            $0.autoGroupIDs = ["g-lab"]
        }
        scene.show(meText, kim("user"))
        scene.server.fail(put, URLError(.cannotConnectToHost))
        form.role = "admin"
        await form.save()
        #expect(form.problem == .unreachable)
        #expect(form.saved == .nothing)
        #expect(text(form.noticeTitle) == "Nothing was saved")
        #expect(page.user?.role == "user")
        page.finishEditing()
        #expect(page.report == nil)
    }

    /// The role was saved after all, so going back takes it away again. The user was not asked about that.
    @Test func whatIsAChangeOnlyNowIsAsked() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "admin" }
        scene.show(meText, kim("admin"))
        form.role = "user"
        #expect(form.warning() == nil)
        #expect(form.canSave)
        await form.save()
        #expect(scene.writes.count == 1)
        #expect(form.problem == nil)
        #expect(text(form.noticeTitle) == "Only some of your changes were saved")
        #expect(form.warning() != nil)
        scene.server.answer(put, 200, kim("user"))
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(form.report?.isDone == true)
    }

    /// Saved, taken back, and picked again. Compared with how the form opened nothing was saved, so there is no notice either.
    @Test func aNewRiskIsAskedRightAway() async throws {
        let scene = try await UserScene()
        scene.show(meText, kim("admin"))
        let (form, _) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "auditor" }
        scene.show(meText, kim("auditor"))
        await saveIntoTheUnknown(scene, form) { $0.role = "admin" }
        scene.show(meText, kim("admin"))
        form.role = "auditor"
        #expect(form.warning() == nil)
        #expect(form.questionCount == 0)
        let wasBusy = wasBusy(at: { form.questionCount }) { form.isSaving }
        await form.save()
        #expect(wasBusy() == false)
        #expect(scene.writes.count == 2)
        #expect(form.saved == .nothing)
        #expect(form.questionCount == 1)
        #expect(form.warning() != nil)
    }

    // MARK: Refused

    enum Refusal: CaseIterable { case forbidden, gone, waiting }

    /// Nothing was saved, but the page behind the form may be old.
    @Test(arguments: Refusal.allCases, [true, false]) func aRefusalLoadsThePageAgain(_ refusal: Refusal, _ isListBack: Bool) async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        let looks = "GET /api/users"
        let now = refusal == .waiting ? "[\(meText),\(userText(isPending: true))]" : refusal == .gone ? "[\(meText)]" : "[\(meText),\(kim("network_admin"))]"
        // The first answer is for the look right before the change.
        if refusal == .forbidden { scene.server.answer(put, 403) } else { scene.server.answer(looks, 200, now) }
        if refusal == .forbidden { scene.server.answer(looks, isListBack ? 200 : 500, isListBack ? now : "", onceSent: put) }
        form.autoGroupIDs = ["g-lab", "g-servers"]
        await form.save()
        #expect(form.problem == (refusal == .forbidden ? .forbidden : refusal == .gone ? .notFound : .unexpectedResponse))
        #expect(form.saved == .nothing)
        #expect(form.report == nil)
        if isListBack || refusal != .forbidden {
            #expect(form.closingReport == nil)
            #expect(page.user?.role == (refusal == .gone ? nil : refusal == .waiting ? "user" : "network_admin"))
            #expect((page.user?.state == .pending) == (refusal == .waiting))
        } else {
            #expect(form.closingReport == UserSaveReport(result: .nothing, isReloaded: false))
        }
    }

    enum Blur: CaseIterable { case fieldsMissing, entryMissing }

    /// The list came, but it does not say what the user has now.
    @Test(arguments: Blur.allCases) func aListThatCannotTellIsNoNo(_ blur: Blur) async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        switch blur {
        case .fieldsMissing: scene.show(meText, #"{"id":"u-kim","name":"Kim"}"#, onceSent: put)
        case .entryMissing: scene.show(meText, "5", onceSent: put)
        }
        form.role = "auditor"
        await form.save()
        #expect(form.saved == .unknown)
        #expect(form.closingReport == UserSaveReport(result: .unknown, isReloaded: true))
        // The next attempt looks again, and it was saved.
        scene.show(meText, kim("auditor"))
        await form.save()
        #expect(scene.writes.count == 1)
        #expect(form.report?.isDone == true)
    }

    /// Deleted by somebody else, so nothing of the change is left.
    @Test func aUserWhoIsGoneHasNothingSaved() async throws {
        let scene = try await UserScene()
        let (form, page) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "auditor" }
        scene.show(meText)
        await form.save()
        #expect(scene.writes.count == 1)
        #expect(form.problem == .notFound)
        #expect(form.saved == .nothing)
        #expect(page.user == nil)
    }

    // MARK: Conflicts

    @Test(arguments: [true, false]) func whatSomebodyElseChangedIsAsked(_ keepsOwn: Bool) async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        scene.show(meText, kim("admin", ["g-servers"]))
        form.role = "auditor"
        form.autoGroupIDs = []
        await form.save()
        #expect(form.conflicts.map(\.field) == ["auto_groups", "role"])
        #expect(form.hasNotice)
        #expect(!form.canSave)
        #expect(scene.writes.isEmpty)
        form.keepsOwn = ["role": keepsOwn]
        #expect(!form.canSave)
        form.keepsOwn = ["role": keepsOwn, "auto_groups": keepsOwn]
        #expect(form.canSave)
        form.resolve()
        #expect(form.role == (keepsOwn ? "auditor" : "admin"))
        #expect(form.autoGroupIDs == (keepsOwn ? [] : ["g-servers"]))
        // Compared with what is there now, so it asks about the group of the other person.
        #expect(form.warning().map { text($0.consequence) }?.contains("servers") == (keepsOwn ? true : nil))
        scene.server.answer(put, 200, kim("auditor", []))
        await form.save()
        #expect(scene.writes.count == (keepsOwn ? 1 : 0))
        #expect(form.report?.isDone == true)
    }

    @Test func aConflictStillSaysWhatWasSaved() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "auditor" }
        scene.show(meText, kim("auditor"))
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        form.autoGroupIDs = ["g-lab", "g-servers"]
        await form.save()
        #expect(form.saved == .some)
        scene.show(meText, kim("admin"))
        form.role = "network_admin"
        await form.save()
        #expect(form.conflicts.map(\.field) == ["role"])
        #expect(text(form.noticeTitle) == "Only some of your changes were saved")
    }

    /// Several attempts, and only the first was saved. Nobody may take that for somebody else's change.
    @Test func theOwnEarlierChangeIsNoConflict() async throws {
        let scene = try await UserScene()
        let (form, _) = try await scene.form()
        await saveIntoTheUnknown(scene, form) { $0.role = "auditor" }
        // The look before the next attempt fails too.
        form.role = "admin"
        await form.save()
        #expect(form.saved == .unknown)
        #expect(scene.writes.count == 1)
        scene.show(meText, kim("auditor"))
        scene.server.answer(put, 200, kim("admin"))
        await form.save()
        #expect(form.conflicts.isEmpty)
        #expect(form.report?.isDone == true)
    }

    // MARK: The form itself

    /// The notice is at the top, and "Save" can be tapped from anywhere in the form.
    @Test func aFailedSaveShowsItsNotice() async throws {
        let scene = try await UserScene()
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        let (form, _) = try await scene.form()
        form.role = "auditor"
        let window = try show(UserEditView(model: form) {}.dynamicTypeSize(.accessibility5), height: 400)
        defer { window.isHidden = true }
        func fields() -> UIScrollView? { scrollView(in: window) { $0.bounds.height > 0 && $0.contentSize.height > $0.bounds.height } }
        await wait(atMost: .seconds(15)) { fields() != nil }
        let page = try #require(fields())
        for _ in 0..<50 where page.contentOffset.y <= 0 {
            page.contentOffset.y = page.contentSize.height - page.bounds.height
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(page.contentOffset.y > 0)
        await form.save()
        await wait(atMost: .seconds(15)) { page.contentOffset.y <= -page.adjustedContentInset.top }
    }
}
