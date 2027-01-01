import Foundation
import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct GroupEditTests {
    private let put = "PUT /api/groups/g-servers"
    private let post = "POST /api/groups"

    // MARK: Questions

    @Test func removingMembersAsks() async throws {
        let scene = try await GroupScene()
        scene.show(groupText("servers", ["p1", "p2"]))
        let (form, _) = try await scene.form()
        form.memberIDs = ["p2"]
        let warning = try #require(form.warning())
        #expect(text(warning.title) == "Save the changes to the group “servers”?")
        #expect(text(warning.consequence) == "1 peer leaves this group: nas.\n\n1 active policy uses this group: web. Other policies may still allow access.")
        #expect(warning.selfLockout == nil)
        form.memberIDs = []
        #expect(text(try #require(form.warning()).consequence).hasPrefix("2 peers leave this group: nas, router.\n\nNo peer is left in it then.\n\n"))
        #expect(scene.writes.isEmpty)
    }

    @Test func withoutThePoliciesTheQuestionSaysSo() async throws {
        let scene = try await GroupScene()
        scene.server.answer("GET /api/policies", 500)
        let (form, _) = try await scene.form()
        form.memberIDs = ["p2"]
        #expect(text(try #require(form.warning()).consequence).hasSuffix("Carnelian could not read the policies, so it cannot say which ones this affects."))
    }

    @Test func addingMembersDoesNotAsk() async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        form.memberIDs = ["p1", "p2"]
        form.name = "cellar"
        #expect(form.warning() == nil)
        #expect(form.canSave)
        let (new, _) = try await scene.newForm()
        new.name = "attic"
        #expect(new.warning() == nil)
    }

    @Test func removingThisDeviceWarns() async throws {
        let scene = try await GroupScene()
        scene.show(groupText("servers", ["p1", "p2"]))
        let (form, _) = try await scene.form(ownAddresses: ["100.64.0.1"])
        form.memberIDs = ["p1"]
        #expect(form.warning()?.selfLockout == nil)
        form.memberIDs = ["p2"]
        #expect(form.warning()?.selfLockout.map(text)?.contains("the device you are using") == true)
    }

    // MARK: What the form takes

    @Test func aTakenNameIsRefused() async throws {
        let scene = try await GroupScene()
        for form in [try await scene.form().0, try await scene.newForm().0] {
            for name in ["lab", " lab ", "All"] {
                form.name = name
                #expect(form.nameProblem == .taken, "\(name)")
                #expect(!form.canSave)
                await form.save()
            }
            form.name = "  "
            #expect(form.nameProblem == .empty)
            #expect(!form.canSave)
            // The server makes a difference there.
            form.name = "Lab"
            #expect(form.nameProblem == nil)
            #expect(form.canSave)
        }
        #expect(scene.writes.isEmpty)
    }

    /// Two groups got one name in the web. Their members can still be changed.
    @Test func aNameThatIsTwiceAlreadyIsNoProblem() async throws {
        let scene = try await GroupScene()
        scene.show(groupText("lab", ["p1"], id: "a"), groupText("lab", [], id: "b"))
        let (form, _) = try await scene.form("a")
        form.memberIDs = ["p1", "p2"]
        #expect(form.nameProblem == nil)
        #expect(form.canSave)
    }

    @Test func spacesAroundTheNameAreCut() async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        form.name = " servers "
        #expect(!form.hasChanges)
        #expect(!form.canSave)
        scene.server.answer(put, 200, groupText("cellar", ["p1"], id: "g-servers"))
        form.name = " cellar "
        await form.save()
        #expect(try scene.body(put)["name"] == .string("cellar"))
        #expect(form.report?.isEmpty == true)
    }

    /// Not even if a page would offer it.
    @Test func allCannotBeEdited() async throws {
        let scene = try await GroupScene()
        let page = scene.page("g-All")
        await page.edit(GroupRights(scene.session))
        #expect(page.editing == nil)
        #expect(!page.offersEditing(GroupRights(scene.session)))
        #expect(scene.page("g-servers").offersEditing(GroupRights(scene.session)))
        // Fewer members than it counts: saving would throw the others out.
        scene.show(groupText("servers", ["p1"], count: 3))
        await scene.groups.load()
        #expect(!scene.page("g-servers").offersEditing(GroupRights(scene.session)))
    }

    @Test(arguments: ["jwt", "integration"]) func aLoginGroupKeepsItsName(_ issued: String) async throws {
        let scene = try await GroupScene()
        scene.show(groupText("servers", ["p1"], more: #","issued":"\#(issued)""#))
        let (form, _) = try await scene.form()
        #expect(form.keepsName)
        form.name = "cellar"
        #expect(!form.hasChanges)
        form.memberIDs = ["p1", "p2"]
        #expect(form.change == GroupChange(adding: ["p2"]))
        #expect(form.canSave)
    }

    @Test func theMembersComeFirst() async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form("g-lab")
        #expect(form.candidates.map(\.name) == ["router", "nas"])
        form.memberIDs = ["p1"]
        // Nothing jumps under the finger.
        #expect(form.candidates.map(\.name) == ["router", "nas"])
    }

    @Test func withoutThePeersOnlyTheMembersAreThere() async throws {
        let peers = try await PeerScene(user: #"{"id":"user-one","permissions":{"modules":{"groups":{"read":true,"update":true}}}}"#)
        let session = try peers.session
        let groups = GroupStore(session: session)
        let page = GroupDetailModel(id: "g-servers", groups: groups, peers: PeerStore(session: session), session: session)
        await page.edit(GroupRights(session))
        let form = try #require(page.editing)
        #expect(!form.knowsPeers)
        #expect(form.candidates.map(\.id) == ["p1"])
        #expect(form.peersProblem == nil)
        #expect(!peers.server.lines.contains("GET /api/peers"))
    }

    // MARK: Saving

    @Test func savingSendsTheDifferenceAndLoadsAgain() async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        // Somebody else added p3 meanwhile.
        scene.show(groupText("servers", ["p1", "p3"]), groupText("lab", ["p2"]))
        scene.server.answer(put, 200, groupText("servers", ["p3", "p2"]))
        form.memberIDs = ["p2"]
        let peers = scene.server.lines.count { $0 == "GET /api/peers" }
        await form.save()
        #expect(try scene.body(put)["peers"] == .array([.string("p3"), .string("p2")]))
        #expect(form.report == GroupSaveReport(isReloaded: true))
        // The peers show their groups.
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == peers + 1)
        page.finishEditing()
        #expect(page.report?.isEmpty == true)
        await form.save()
        #expect(scene.writes.count == 1)
    }

    @Test func aRefusalKeepsTheForm() async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 422, #"{"message":"peer with id p2 not found"}"#)
        form.memberIDs = ["p1", "p2"]
        for attempt in 1...2 {
            await form.save()
            #expect(form.problem == .rejected(message: "peer with id p2 not found"))
            #expect(form.saved == .nothing)
            #expect(form.report == nil)
            #expect(form.canSave)
            #expect((form.attemptCount, form.noticeCount) == (attempt, attempt))
        }
        page.finishEditing()
        #expect(page.report == nil)
    }

    /// The server can fail after it saved.
    @Test func aFailureThatSavedEverythingEndsTheForm() async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        scene.server.answer(put, 500)
        scene.server.answer("GET /api/groups", 200, "[\(groupText("cellar", ["p1", "p2"], id: "g-servers"))]")
        form.name = "cellar"
        form.memberIDs = ["p1", "p2"]
        await form.save()
        #expect(form.report?.isEmpty == true)
        #expect(form.problem == nil)
    }

    /// Nobody knows then, and what was sent must not count as somebody else's later.
    @Test func afterAnUnknownRefusalTheServerIsAskedFirst() async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 500)
        scene.server.answer("GET /api/groups", 500)
        form.name = "cellar"
        form.memberIDs = ["p1", "p2"]
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The change may not have been saved completely.")
        #expect(form.closingReport == GroupSaveReport(isReloaded: false, isUnknown: true))

        // It was saved. Going back takes p2 out again, and nobody was asked about that.
        scene.server.answer("GET /api/groups/g-servers", 200, groupText("cellar", ["p1", "p2"], id: "g-servers"))
        scene.server.answer(put, 200, groupText("attic", ["p1"], id: "g-servers"))
        form.name = "attic"
        form.memberIDs = ["p1"]
        #expect(form.warning() == nil)
        await form.save()
        #expect(scene.writes.count == 1)
        #expect(text(form.noticeTitle) == "Only some of your changes were saved")
        #expect(form.closingReport?.isEmpty == false)
        #expect(form.warning() != nil)
        await form.save()
        #expect(form.otherName == nil)
        #expect(try scene.body(put)["name"] == .string("attic"))
        #expect(try scene.body(put)["peers"] == .array([.string("p1")]))
        #expect(form.report != nil)
        page.finishEditing()
    }

    /// The first name was saved after all, the second one was not. What is on the server has to be said, also after Cancel.
    @Test(arguments: [true, false], [true, false]) func anEarlierSaveIsNotForgotten(_ isRefused: Bool, _ isListBack: Bool) async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 500)
        scene.server.answer("GET /api/groups", 500)
        form.name = "cellar"
        await form.save()
        #expect(form.saved == .unknown)

        scene.show(groupText("cellar", ["p1"], id: "g-servers"))
        if !isListBack { scene.server.answer("GET /api/groups", 500) }
        if isRefused { scene.server.answer(put, 422, #"{"message":"no"}"#) } else { scene.server.fail(put, URLError(.cannotConnectToHost)) }
        form.name = "attic"
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(form.problem == (isRefused ? .rejected(message: "no") : .unreachable))
        // After the refusal without the list, nobody knows about the second name.
        #expect(text(form.noticeTitle) == (isRefused && !isListBack ? "The change may not have been saved completely." : "Only some of your changes were saved"))

        page.finishEditing()
        let report = try #require(page.report)
        #expect(!report.isEmpty)
        #expect(report.isReloaded == isListBack)
        #expect(report.sentences.map(text).contains { $0.contains("old values") } == !isListBack)
        #expect(page.group?.name == (isListBack ? "cellar" : "servers"))
    }

    /// The peer left, came back and leaves again. Compared with how the form opened nothing was saved, so there is no notice either.
    @Test func aPeerWhoLeavesOnlyNowIsAskedRightAway() async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        func saveIntoTheUnknown(_ members: Set<String>) async {
            scene.server.answer(put, 422, #"{"message":"no"}"#)
            scene.server.answer("GET /api/groups", 500, onceSent: put)
            form.memberIDs = members
            await form.save()
            #expect(form.saved == .unknown)
        }
        await saveIntoTheUnknown([])
        scene.show(groupText("servers", []))
        await saveIntoTheUnknown(["p1"])
        scene.show(groupText("servers", ["p1"]))
        form.memberIDs = []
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

    /// Nothing was saved, but the page behind the form may be old.
    @Test(arguments: [true, false], [true, false]) func aRefusalLoadsThePageAgain(_ isGone: Bool, _ isListBack: Bool) async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        if isGone { scene.server.answer("GET /api/groups/g-servers", 404) } else { scene.server.answer(put, 403) }
        scene.server.answer("GET /api/groups", isListBack ? 200 : 500, isListBack ? "[\(isGone ? groupText("lab", ["p2"]) : groupText("attic", ["p1"], id: "g-servers"))]" : "")
        form.memberIDs = ["p1", "p2"]
        await form.save()
        #expect(form.problem == (isGone ? .notFound : .forbidden))
        #expect(form.saved == .nothing)
        #expect(form.report == nil)
        #expect(form.closingReport == (isListBack ? nil : GroupSaveReport(isReloaded: false)))
        if isListBack { #expect(page.group?.name == (isGone ? nil : "attic")) }
    }

    /// The first name was saved and taken back without a clear answer, and the third attempt is never sent.
    @Test(arguments: [true, false]) func aNameThatWasTakenBackDoesNotStayOnThePage(_ isListBack: Bool) async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 500)
        scene.show(groupText("cellar", ["p1"], id: "g-servers"))
        form.name = "cellar"
        form.memberIDs = ["p1", "p2"]
        await form.save()
        #expect(form.saved == .some)
        #expect(page.group?.name == "cellar")

        scene.server.answer("GET /api/groups", 500)
        form.name = "servers"
        form.memberIDs = ["p1"]
        await form.save()
        #expect(form.saved == .unknown)

        scene.show(groupText("servers", ["p1"]))
        if !isListBack { scene.server.answer("GET /api/groups", 500) }
        scene.server.fail(put, URLError(.cannotConnectToHost))
        form.name = "attic"
        await form.save()
        #expect(form.saved == .nothing)
        #expect(form.problem == .unreachable)
        #expect(page.group?.name == (isListBack ? "servers" : "cellar"))
        page.finishEditing()
        #expect(page.report == nil || !isListBack)
        guard !isListBack else { return }
        // "Groups not loaded" says that the name may be old, and no form opens with it.
        #expect(scene.groups.problem != nil)
        await page.edit(GroupRights(scene.session))
        #expect(page.editing == nil)
    }

    @Test func aConflictStillSaysWhatWasSaved() async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        scene.server.answer(put, 500)
        scene.show(groupText("cellar", ["p1"], id: "g-servers"))
        scene.server.answer("GET /api/groups/g-servers", 200, groupText("servers", ["p1"]))
        form.name = "cellar"
        form.memberIDs = ["p1", "p2"]
        await form.save()
        #expect(text(form.noticeTitle) == "Only some of your changes were saved")
        scene.show(groupText("den", ["p1"], id: "g-servers"))
        form.name = "attic"
        await form.save()
        #expect(form.otherName == "den")
        #expect(text(form.noticeTitle) == "Only some of your changes were saved")
        page.finishEditing()
        #expect(page.report?.isEmpty == false)
    }

    enum Blur: CaseIterable { case membersMissing, entryMissing }

    /// The list came, but it does not say what the group has now.
    @Test(arguments: Blur.allCases) func aListThatCannotTellIsNoNo(_ blur: Blur) async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        scene.server.answer(put, 500)
        switch blur {
        case .membersMissing: scene.server.answer("GET /api/groups", 200, "[\(groupText("cellar", ["p1", "p2"], count: 3, id: "g-servers"))]")
        case .entryMissing: scene.server.answer("GET /api/groups", 200, "[\(groupText("lab", ["p2"])),5]")
        }
        form.name = "cellar"
        form.memberIDs = ["p1", "p2"]
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The change may not have been saved completely.")
        #expect(form.closingReport?.isEmpty == false)
        // The next attempt looks again, and it was saved.
        scene.show(groupText("cellar", ["p1", "p2"], id: "g-servers"))
        await form.save()
        #expect(scene.writes.count == 1)
        #expect(form.report?.isEmpty == true)
    }

    /// If only the name was sent, the members do not matter.
    @Test func theNameAloneIsComparedWithoutTheMembers() async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        scene.server.answer(put, 500)
        scene.server.answer("GET /api/groups", 200, "[\(groupText("cellar", ["p1"], count: 3, id: "g-servers"))]")
        form.name = "cellar"
        await form.save()
        #expect(form.report?.isEmpty == true)
    }

    @Test(arguments: [true, false]) func aLostAnswerIsNotCalledSaved(_ isReloaded: Bool) async throws {
        let scene = try await GroupScene()
        let (form, page) = try await scene.form()
        scene.server.fail(put, URLError(.networkConnectionLost))
        if !isReloaded { scene.server.answer("GET /api/groups", 500) }
        form.name = "cellar"
        await form.save()
        #expect(form.report?.isEmpty == false)
        page.finishEditing()
        let report = try #require(page.report)
        #expect(report == GroupSaveReport(isReloaded: isReloaded, isUnknown: true))
        #expect(report.sentences.map(text).contains { $0.contains("old values") } == !isReloaded)
        #expect(!report.sentences.map(text).joined().contains("was saved"))
        #expect(scene.writes.count == 1)
        guard !isReloaded else { return }
        // No form with values that may be old.
        await page.edit(GroupRights(scene.session))
        #expect(page.editing == nil)
        #expect(page.report != nil)
        scene.show(groupText("cellar", ["p1"], id: "g-servers"))
        await page.edit(GroupRights(scene.session))
        #expect(page.editing?.name == "cellar")
        #expect(page.report == nil)
    }

    // MARK: Conflicts

    @Test(arguments: [true, false]) func aNameFromSomebodyElseIsAsked(_ keepsOwn: Bool) async throws {
        let scene = try await GroupScene()
        let (form, _) = try await scene.form()
        scene.show(groupText("attic", ["p1"], id: "g-servers"))
        scene.server.answer(put, 200, groupText("cellar", ["p1"], id: "g-servers"))
        form.name = "cellar"
        await form.save()
        #expect(form.otherName == "attic")
        #expect(form.hasNotice)
        #expect(!form.canSave)
        #expect(scene.writes.isEmpty)
        form.keepsOwnName = keepsOwn
        #expect(form.canSave)
        form.resolve()
        await form.save()
        #expect(scene.writes.count == (keepsOwn ? 1 : 0))
        #expect(form.name == (keepsOwn ? "cellar" : "attic"))
        #expect(form.report?.isEmpty == true)
    }

    // MARK: New groups

    @Test(arguments: [true, false]) func aNewGroupIsSelectedAfterwards(_ isReloaded: Bool) async throws {
        let scene = try await GroupScene()
        let (form, new) = try await scene.newForm()
        #expect(!form.canSave)
        form.name = " attic "
        form.memberIDs = ["p2"]
        let made = groupText("attic", ["p2"], id: "g-new")
        scene.server.answer(post, 200, made)
        // The new one opens also if the list does not come.
        if isReloaded { scene.show(groupText("lab", ["p2"]), made) } else { scene.server.answer("GET /api/groups", 500) }
        await form.save()
        #expect(try scene.body(post) == json(#"{"name":"attic","peers":["p2"]}"#))
        #expect(new.finish() == "g-new")
        #expect(new.form == nil)
        #expect(new.report == nil)
        #expect(scene.groups.list?.items.contains { $0.id == "g-new" } == true)
        #expect(scene.page("g-new").group != nil)
    }

    @Test func aRefusedNewGroupKeepsTheForm() async throws {
        let scene = try await GroupScene()
        let (form, new) = try await scene.newForm()
        scene.server.answer(post, 409, #"{"message":"group with name attic already exists"}"#)
        form.name = "attic"
        await form.save()
        #expect(form.problem == .rejected(message: "group with name attic already exists"))
        #expect(text(form.noticeTitle) == "Nothing was saved")
        #expect(form.report == nil)
        #expect(new.finish() == nil)
        #expect(new.report == nil)
    }

    /// It may be from somebody else, so it is neither opened nor called saved.
    @Test func anUnconfirmedGroupThatIsThereIsNamed() async throws {
        let scene = try await GroupScene()
        let (form, new) = try await scene.newForm()
        scene.server.answer(post, 500)
        scene.show(groupText("attic", [], id: "g-new"))
        form.name = "attic"
        await form.save()
        #expect(new.finish() == nil)
        #expect(new.report == GroupSaveReport(isReloaded: true, isUnknown: true, newName: "attic"))
        #expect(text(try #require(new.report?.sentences.first)).contains("attic is in the list now"))
        await scene.groups.load()
        #expect(new.report == nil)
    }

    @Test func anUnconfirmedGroupThatIsNotThereCanBeTriedAgain() async throws {
        let scene = try await GroupScene()
        let (form, new) = try await scene.newForm()
        scene.server.answer(post, 500)
        form.name = "attic"
        await form.save()
        #expect(form.saved == .notThere)
        #expect(form.report == nil)
        #expect(text(form.noticeTitle) == "The group is not on the server")
        scene.server.answer(post, 200, groupText("attic", [], id: "g-new"))
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(new.finish() == "g-new")
    }

    /// The new group may be the entry that could not be read.
    @Test func anUnreadableEntryMayBeTheNewGroup() async throws {
        let scene = try await GroupScene()
        let (form, new) = try await scene.newForm()
        scene.server.answer(post, 500)
        scene.server.answer("GET /api/groups", 200, "[5]")
        form.name = "attic"
        await form.save()
        #expect(form.saved == .unknown)
        // The server takes no name twice, so trying again is safe.
        scene.server.answer(post, 409, #"{"message":"group with name attic already exists"}"#)
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(text(form.noticeTitle) == "The group may have been created")
        _ = new.finish()
        #expect(new.report?.isEmpty == false)
    }

    /// Nothing is sent a second time before the list has been seen.
    @Test func anUnconfirmedGroupIsLookedForFirst() async throws {
        let scene = try await GroupScene()
        let (form, new) = try await scene.newForm()
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer("GET /api/groups", 500)
        form.name = "attic"
        await form.save()
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The group may have been created")
        #expect(scene.writes.count == 1)
        // Closing the form now leaves the same on the list.
        #expect(form.closingReport == GroupSaveReport(isReloaded: false, isUnknown: true, newName: "attic"))
        scene.show(groupText("attic", [], id: "g-new"))
        await form.save()
        #expect(scene.writes.count == 1)
        #expect(new.finish() == nil)
        #expect(new.report?.isReloaded == true)
    }

    // MARK: Locks

    enum Way: CaseIterable { case saved, created, refused, unconfirmed, deleted }

    /// One text for a new group and a changed one, so it has to be true for both.
    @Test(arguments: Way.allCases) func noteAfterALock(_ way: Way) async throws {
        let scene = try await GroupScene()
        let line = switch way {
        case .saved, .refused: put
        case .created, .unconfirmed: post
        case .deleted: "DELETE /api/groups/g-lab"
        }
        let gate = Gate()
        gate.close()
        scene.server.hold(line, at: gate)
        let run: () async -> Void
        switch way {
        case .saved, .refused:
            scene.server.answer(line, way == .saved ? 200 : 500, groupText("cellar", ["p1"], id: "g-servers"))
            let form = try await scene.form().0
            form.name = "cellar"
            run = form.save
        case .created, .unconfirmed:
            scene.server.answer(line, way == .created ? 200 : 500, groupText("attic", [], id: "g-new"))
            let form = try await scene.newForm().0
            form.name = "attic"
            run = form.save
        case .deleted:
            scene.server.answer(line)
            run = try #require(await scene.page("g-lab").deleteWarning()).perform
        }
        let change = Task { await run() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await change.value
        let isDone = way != .refused && way != .unconfirmed
        let note = try #require(scene.peers.app.changes.note)
        #expect(note == ConfirmedChanges.Note(change: way == .deleted ? .groupDeletion : .group, isDone: isDone))
        guard way != .deleted else { return }
        let view = ChangeNoteView(note: note)
        #expect(text(view.title) == (isDone ? "The group was saved" : "Saving was interrupted"))
        #expect(text(view.text).contains("Your new or changed group"))
        #expect(!text(view.text).contains("change to a group"))
    }

    // MARK: The form itself

    @Observable final class Asking {
        var warning: ChangeWarning?
        var questionCount = 0
        var isShown = false
        let second = Asking.question()
        static func question() -> ChangeWarning { ChangeWarning(title: "?", consequence: "?", selfLockout: nil, actionTitle: "?") {} }
    }

    struct AskingForm: View {
        @Bindable var asking: Asking
        var body: some View {
            FormShell(
                title: "?", canSave: true, isSaving: false, hasChanges: true, isDone: false, attemptCount: 0, noticeCount: 0,
                questionCount: asking.questionCount, result: { [] }, question: { asking.second }, warning: $asking.warning, save: {}, finish: {}
            ) { Text(verbatim: "?").onAppear { asking.isShown = true } }
        }
    }

    /// The new question comes in the moment in which the old one goes, or without an old one.
    @Test(arguments: [true, false]) func aNewQuestionIsShownAndStays(_ hasOld: Bool) async throws {
        let asking = Asking()
        let window = try show(AskingForm(asking: asking), height: 700)
        defer { window.isHidden = true }
        func sheet() -> UIViewController? {
            let shown = window.rootViewController?.presentedViewController
            return shown?.isBeingDismissed == true || shown?.isBeingPresented == true ? nil : shown
        }
        await wait(atMost: .seconds(15)) { asking.isShown }
        if hasOld {
            asking.warning = Asking.question()
            await wait(atMost: .seconds(15)) { sheet() != nil }
        }
        let old = sheet()
        #expect((old != nil) == hasOld)
        asking.questionCount += 1
        asking.warning = nil
        await wait(atMost: .seconds(15)) { sheet() != nil && sheet() !== old }
        try await Task.sleep(for: .seconds(1))
        #expect(sheet() != nil && sheet() !== old)
        #expect(asking.warning?.id == asking.second.id)
        // Not taken for one that was swiped away.
        #expect(asking.second.run.start({}, then: {}) != nil)
    }

    /// The notice is at the top, and "Save" can be tapped from anywhere in the form.
    @Test func aFailedSaveShowsItsNotice() async throws {
        let scene = try await GroupScene()
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        let (form, _) = try await scene.form()
        form.name = "cellar"
        let window = try show(GroupEditView(model: form) {}.dynamicTypeSize(.accessibility5), height: 400)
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
