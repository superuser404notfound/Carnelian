import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

private let (oldOne, newOne) = ("Old-secret1", "New-secret2")

@Suite(.timeLimit(.minutes(1)))
struct PasswordModelTests {
    private let line = "PUT /api/users/user-one/password"

    private func form(_ scene: UserScene, old: String = oldOne, new: String = newOne, repeated: String? = nil) -> PasswordModel {
        let model = PasswordModel(userID: "user-one", repository: scene.users.repository, session: scene.session)
        (model.old, model.new, model.repeated) = (old, new, repeated ?? new)
        return model
    }

    private func isEmpty(_ model: PasswordModel) -> Bool { model.old.isEmpty && model.new.isEmpty && model.repeated.isEmpty }

    // MARK: Who gets the form

    private func isOffered(_ id: String = "user-one", source: String? = "local", builtIn: String = "true", changes: Bool = true, readsAccount: Bool = true) async throws -> Bool {
        let scene = try await UserScene(readsAccount: readsAccount)
        let more = source.map { #""idp_id":"\#($0)","status""# } ?? #""status""#
        scene.show(meText.replacing(#""status""#, with: more), userText().replacing(#""status""#, with: more))
        scene.server.answer("GET /api/accounts", 200, #"[{"id":"a","settings":{"embedded_idp_enabled":\#(builtIn)}}]"#)
        let page = scene.page(id)
        #expect(!page.offersPassword(scene.session))
        await page.refresh()
        if !changes { try scene.peers.model.setReadOnly(true, for: scene.peers.home) }
        return page.offersPassword(try scene.peers.session)
    }

    @Test func thePasswordIsOnTheOwnPageOnly() async throws {
        #expect(try await isOffered())
        #expect(!(try await isOffered("u-kim")))
        #expect(!(try await isOffered(changes: false)))
    }

    /// Also if it is not known.
    @Test func anExternalUserHasNoPassword() async throws {
        #expect(!(try await isOffered(source: "google-x1")))
        #expect(!(try await isOffered(source: nil)))
        #expect(!(try await isOffered(builtIn: "false")))
        #expect(!(try await isOffered(builtIn: "null")))
        #expect(!(try await isOffered(readsAccount: false)))
    }

    // MARK: The rules

    @Test func aWeakPasswordIsNotSent() async throws {
        let scene = try await UserScene()
        for (new, flaws) in [
            ("abc", [.rule(.length), .rule(.digit), .rule(.capital), .rule(.special)]), ("abcdefg1", [.rule(.capital), .rule(.special)]), ("ABCDEFG!", [.rule(.digit)]),
            (oldOne, [.sameAsOld]), ("Aa1-" + String(repeating: "x", count: 69), [.tooLong]),
            // 27 characters, 77 bytes.
            ("Aa1-" + String(repeating: "あ", count: 23) + "xxxx", [.tooLong]),
        ] as [(String, [PasswordModel.Flaw])] {
            let model = form(scene, new: new)
            #expect(model.visibleFlaws == flaws, "\(new)")
            #expect(!model.canSave)
            await model.save()
        }
        for model in [form(scene, repeated: "New-secret3"), form(scene, repeated: ""), form(scene, old: "")] {
            #expect(!model.canSave)
            await model.save()
        }
        #expect(form(scene, repeated: "New-secret3").visibleFlaws == [.notRepeated])
        #expect(form(scene, repeated: "").visibleFlaws.isEmpty)
        #expect(scene.writes.isEmpty)
        #expect(form(scene, new: "Aa1-" + String(repeating: "x", count: 68)).canSave)
    }

    /// Two ways to write the same letter are two passwords for the server.
    @Test func theEntriesAreComparedByteByByte() async throws {
        let scene = try await UserScene()
        #expect(form(scene, new: "Secret-1\u{E9}", repeated: "Secret-1e\u{301}").visibleFlaws == [.notRepeated])
        #expect(form(scene, old: "Secret-1\u{E9}", new: "Secret-1e\u{301}").visibleFlaws.isEmpty)
    }

    // MARK: Saving

    @Test func bothGoToTheServer() async throws {
        let scene = try await UserScene()
        scene.server.answer(line)
        let model = form(scene)
        await model.save()
        #expect(try scene.body(line) == json(#"{"old_password":"\#(oldOne)","new_password":"\#(newOne)"}"#))
        #expect(model.ending == .changed)
        #expect(!model.canSave)
    }

    @Test(arguments: [200, 422, 500, 0]) func passwordsGoAfterEveryAttempt(_ status: Int) async throws {
        let scene = try await UserScene()
        if status == 0 { scene.server.fail(line, URLError(.timedOut)) } else { scene.server.answer(line, status, #"{"message":"old password is required"}"#) }
        let gate = Gate()
        gate.close()
        scene.server.hold(line, at: gate)
        let model = form(scene)
        let saving = Task { await model.save() }
        if status != 0 {
            await gate.waitForArrival()
            // Not in the form any more while the answer is on its way.
            #expect(isEmpty(model))
            #expect(model.isSaving)
        }
        gate.open()
        await saving.value
        #expect(isEmpty(model))
        #expect(!model.isSaving)
        #expect(scene.writes == [line])
    }

    @Test func passwordsGoWithTheLock() async throws {
        let scene = try await UserScene()
        let model = form(scene)
        scene.peers.model.lock()
        #expect(isEmpty(model))
        // One that opens too late does not keep them either.
        let left = form(try await UserScene())
        left.leave()
        #expect(isEmpty(left))
    }

    @Test func aWrongOldPasswordHasTheReasonOfTheServer() async throws {
        let scene = try await UserScene()
        scene.server.answer(line, 422, #"{"message":"failed to update password: current password is incorrect"}"#)
        let model = form(scene)
        await model.save()
        #expect(model.ending == nil)
        #expect(model.attemptCount == 1)
        #expect(model.reason?.quote?.contains("current password is incorrect") == true)
    }

    /// Whatever else answers could repeat what it was sent.
    @Test func anUnknownReasonIsNotShown() async throws {
        let scene = try await UserScene()
        scene.server.answer(line, 422, #"{"message":"bad body: old_password=\#(oldOne) new_password=\#(newOne)"}"#)
        let model = form(scene)
        await model.save()
        let reason = try #require(model.reason)
        #expect(reason.quote == nil)
        #expect(!text(reason.text).contains("secret"))
        #expect(text(reason.text).contains("does not show the server’s reason"))
    }

    /// There is nothing to hide then, so nothing is said about it.
    @Test(arguments: ["{}", #"{"message":""}"#, "", "<html>"]) func aRefusalWithoutAReasonSaysSo(_ body: String) async throws {
        let scene = try await UserScene()
        scene.server.answer(line, 422, body)
        let model = form(scene)
        await model.save()
        let reason = try #require(model.reason)
        #expect(text(reason.text) == "The server refused it and gave no reason.")
        #expect(reason.quote == nil)
    }

    @Test(arguments: [true, false]) func aLostPasswordAnswerSaysTryBoth(isLost: Bool) async throws {
        let scene = try await UserScene()
        if isLost { scene.server.fail(line, URLError(.networkConnectionLost)) } else { scene.server.answer(line, 502) }
        let model = form(scene)
        await model.save()
        #expect(model.ending == .unknown)
        #expect(text(PasswordModel.unknownText).contains("try the new one first and then the old one"))
        // Nothing tries them out.
        #expect(scene.writes == [line])
        #expect(!scene.server.lines.contains { $0.hasPrefix("POST") })
    }

    @Test func aResultAfterTheLockLeavesANote() async throws {
        let scene = try await UserScene()
        scene.server.answer(line)
        let gate = Gate()
        gate.close()
        scene.server.hold(line, at: gate)
        let model = form(scene)
        let saving = Task { await model.save() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await saving.value
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .password, isDone: true))
    }
}
