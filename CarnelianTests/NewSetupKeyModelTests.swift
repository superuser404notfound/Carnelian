import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct NewSetupKeyModelTests {
    private let post = "POST /api/setup-keys", list = SetupKeyScene.list
    /// The plain key is made up.
    private let created = keyText("k-new", name: "lab", type: "one-off", used: 0, limit: 1, groups: []).replacing("A6160****", with: "MADE-UP-KEY")

    private func sheet(_ scene: SetupKeyScene) async throws -> (NewSetupKeySheet, NewSetupKeyModel) {
        let sheet = NewSetupKeySheet(keys: scene.keys, groups: scene.groups)
        await sheet.start(try scene.session)
        let form = try #require(sheet.form)
        form.name = " lab "
        return (sheet, form)
    }

    private func secret(_ form: NewSetupKeyModel) throws -> ShownSecret {
        guard case .secret(let secret, "k-new")? = form.ending else { throw APIError.unexpectedResponse }
        return secret
    }

    // MARK: The form

    @Test func theDefaultsAreTheSafeOnes() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        scene.server.answer(post, 200, created)
        await form.save()
        #expect(try scene.body(post) == json(#"{"name":"lab","type":"one-off","expires_in":604800,"usage_limit":1,"auto_groups":[],"ephemeral":false,"allow_extra_dns_labels":false}"#))
    }

    @Test func oneOffHasNoLimit() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        #expect(!form.isLimitOffered)
        form.isReusable = true
        #expect(form.isLimitOffered)
        form.limitText = "zero"
        #expect(!form.canSave)
        // What was typed for a reusable key does not count any more.
        form.isReusable = false
        #expect(form.canSave)
        form.limitText = "5"
        scene.server.answer(post, 200, created)
        await form.save()
        #expect(try scene.body(post)["usage_limit"] == .int(1))
    }

    @Test func theLimitIsEmptyOrAtLeastOne() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        form.isReusable = true
        for (text, isRight) in [("", true), ("  ", true), ("1", true), (" 12 ", true), ("٣", true), ("0", false), ("-1", false), ("1.5", false), ("12a", false), ("99999999999999999999", false)] {
            form.limitText = text
            #expect(form.isLimitWrong == !isRight, "\(text)")
            #expect(form.canSave == isRight, "\(text)")
        }
        form.limitText = "٣"
        scene.server.answer(post, 200, created)
        await form.save()
        #expect(try scene.body(post)["usage_limit"] == .int(3))
    }

    @Test func theDaysAreLimitedUnlessItNeverExpires() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        #expect(form.days == 7)
        for (days, isRight) in [(nil, false), (0, false), (1, true), (365, true), (366, false)] as [(Int?, Bool)] {
            form.days = days
            #expect(form.canSave == isRight)
        }
        form.neverExpires = true
        #expect(form.canSave)
        scene.server.answer(post, 200, created)
        await form.save()
        #expect(try scene.body(post)["expires_in"] == .int(0))
    }

    @Test func aNameIsNeeded() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        form.name = "  "
        #expect(!form.canSave)
        await form.save()
        #expect(scene.writes.isEmpty)
    }

    @Test func allIsNotOffered() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        #expect(form.groups?.map(\.displayName) == ["lab", "servers"])
    }

    @Test func aKeyWithoutLimitWarns() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        for (isReusable, limit, neverExpires, words) in [
            (false, "", false, nil), (false, "", true, nil), (true, "5", false, nil),
            (true, "", false, "Whoever gets hold of this key can add any number of devices until it expires."),
            (true, "5", true, "This key goes on working until it is used up, so whoever finds it later can still add devices."),
            (true, "", true, "Whoever gets hold of this key can add any number of devices, until you revoke or delete it."),
        ] as [(Bool, String, Bool, String?)] {
            (form.isReusable, form.limitText, form.neverExpires) = (isReusable, limit, neverExpires)
            #expect(form.risk.map(text) == words)
        }
    }

    @Test func withoutTheRightThereIsNoForm() async throws {
        let scene = try await SetupKeyScene(rights: #""read":true"#)
        let sheet = NewSetupKeySheet(keys: scene.keys, groups: scene.groups)
        await sheet.start(try scene.session)
        #expect(sheet.form == nil)
    }

    // MARK: The key

    @Test func theKeyGoesWithTheLock() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        scene.server.answer(post, 200, created)
        await form.save()
        let secret = try secret(form)
        #expect(secret.text == "MADE-UP-KEY")
        #expect(secret.kind == .setupKey(name: "lab", expiresAt: Date(timeIntervalSince1970: 4_071_284_382)))
        #expect(!form.canSave)
        #expect(scene.keys.list?.items.map(\.id) == ["k1"])
        scene.peers.model.lock()
        #expect(secret.text == nil)
    }

    @Test func aKeyThatComesAfterTheLockIsNotKept() async throws {
        let scene = try await SetupKeyScene(), gate = Gate()
        let (_, form) = try await sheet(scene)
        scene.server.answer(post, 200, created)
        gate.close()
        scene.server.hold(post, at: gate)
        let creation = Task { await form.save() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await creation.value
        #expect(try secret(form).text == nil)
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .newSetupKey, isDone: true))
    }

    /// iOS took the page away, and nobody has the key. The list says so until the key is deleted.
    @Test func aPageThatClosedByItselfIsNamed() async throws {
        let scene = try await SetupKeyScene(), session = try scene.session
        scene.server.answer(post, 200, created)
        do {
            let (sheet, form) = try await sheet(scene)
            await form.save()
            sheet.form = nil
            sheet.sheetGone()
            #expect(sheet.form === form)
            #expect(sheet.unseen(session).isEmpty)
        }
        // The list went with it, and nobody holds the key any more.
        await wait { !session.reads.unseen.isEmpty }
        scene.show(keyText(), keyText("k-new", name: "lab"))
        await scene.keys.load()
        let sheet = NewSetupKeySheet(keys: scene.keys, groups: scene.groups)
        let entry = try #require(sheet.unseen(try scene.session).first)
        #expect(text(entry.sentences(in: try scene.session)[0]) == "It showed the setup key “lab”.")
        #expect(text(entry.sentences(in: try scene.session)[1]).hasSuffix("If it gets lost, delete the setup key and create a new one."))
        scene.show(keyText())
        await scene.keys.load()
        #expect(sheet.unseen(session).isEmpty)
    }

    // MARK: A lost answer

    @Test(arguments: ["lost", "500", "hidden"]) func aLostAnswerMayBeTheOne(_ kind: String) async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        switch kind {
        case "lost": scene.server.fail(post, URLError(.networkConnectionLost))
        case "500": scene.server.answer(post, 500)
        default: scene.server.answer(post, 200, keyText("k-new", name: "lab"))
        }
        let new = keyText("k-new", name: "lab")
        scene.server.answer(list, 200, "[\(keyText("k-else", name: "other")),\(new),\(keyText())]", onceSent: post)
        await form.save()
        guard case .found(let keys)? = form.ending else { Issue.record("\(String(describing: form.saved))"); return }
        #expect(keys.map(\.id) == ["k-new"])
        #expect(scene.writes == [post])
        #expect(text(NewSetupKeyModel.foundText(keys, try scene.rights())) == "The server did not confirm the new key. “lab” is in the list now and may be the one. Carnelian did not get the key itself and cannot fetch it later.\n\nIf nobody else made it, delete it and create a new one.")
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        #expect(text(NewSetupKeyModel.foundText(keys, try scene.rights())).hasSuffix("\n\nIf nobody else made it, somebody who may delete setup keys should delete it."))
    }

    /// Two keys can have the same name.
    @Test func aKeyFromBeforeIsNotTheNewOne() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        // Somebody made it while the form was open.
        scene.show(keyText(), keyText("k-old", name: "lab"))
        scene.server.fail(post, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.ending == nil)
        #expect(form.saved == .taken)
        #expect(text(form.noticeTitle) == "There is no new setup key with this name yet")
        #expect(form.noticeSentences.map(text) == ["The server did not confirm it. The setup key with this name was in the list before you tried. A slow server can still create the new one, so Carnelian checks the list first if you save again."])
        #expect(form.canSave)
        #expect(scene.writes == [post])
        // The first one was only slow, so there is no second one.
        scene.show(keyText(), keyText("k-old", name: "lab"), keyText("k-late", name: "lab"))
        await form.save()
        guard case .found(let keys)? = form.ending else { Issue.record("not found"); return }
        #expect(keys.map(\.id) == ["k-late"])
        #expect(scene.writes == [post])
    }

    /// The clear no is only about the second one.
    @Test func aRefusalDoesNotSettleTheAttemptBefore() async throws {
        for hasOld in [false, true] {
            let scene = try await SetupKeyScene()
            let (_, form) = try await sheet(scene)
            if hasOld { scene.show(keyText(), keyText("k-old", name: "lab")) }
            scene.server.fail(post, URLError(.networkConnectionLost))
            await form.save()
            scene.server.stopFailing(post)
            scene.server.answer(post, 422, #"{"message":"no more keys"}"#)
            await form.save()
            #expect(scene.writes == [post, post] && form.saved == (hasOld ? .taken : .notThere))
            #expect(text(form.noticeTitle) == (hasOld ? "There is no new setup key with this name yet" : "The setup key is not in the list so far"))
            #expect(form.noticeSentences.map(text).dropFirst() == ["The latest attempt did not work.", text(APIError.rejected(message: "no more keys").reasonForInvites.text)])
            #expect(form.quote == "“no more keys”")
        }
    }

    /// The form goes while the request is out. The app must not forget it, and not send the same again.
    @Test(arguments: [true, false]) func aRequestThatIsOutIsRemembered(_ works: Bool) async throws {
        let scene = try await SetupKeyScene(), gate = Gate()
        let (sheet, form) = try await sheet(scene)
        scene.server.answer(post, works ? 200 : 422, works ? created : "{}")
        gate.close()
        scene.server.hold(post, at: gate)
        let creation = Task { await form.save() }
        await gate.waitForArrival()
        #expect(scene.keys.isMissingSome && scene.keys.finding == nil)
        sheet.form = nil
        #expect(scene.keys.finding == .unknown && scene.keys.noticeCount == 1)
        await sheet.start(try scene.session)
        let second = try #require(sheet.form)
        second.name = "lab"
        await second.save()
        #expect(second.saved == .unknown && scene.writes == [post])
        gate.open()
        await creation.value
        #expect(!scene.keys.isMissingSome && scene.keys.finding == nil)
    }

    /// The first form goes while its request is out, and the second one asks for another key.
    @Test(arguments: [true, false]) func aRequestThatIsOutDoesNotHideAnotherLostKey(_ arrived: Bool) async throws {
        let scene = try await SetupKeyScene(), gate = Gate()
        let (sheet, form) = try await sheet(scene)
        scene.server.answer(post, 200, created)
        gate.close()
        scene.server.hold(post, at: gate)
        let creation = Task { await form.save() }
        await gate.waitForArrival()
        sheet.form = nil
        await sheet.start(try scene.session)
        let second = try #require(sheet.form)
        second.name = "shop"
        // The first one is at the gate already.
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer(list, 200, "[\(keyText("k-new", name: "lab")),\(keyText())\(arrived ? ",\(keyText("k-shop", name: "shop"))" : "")]", onceSent: post)
        await second.save()
        if arrived {
            guard case .found(let keys)? = second.ending else { Issue.record("\(second.saved)"); return }
            #expect(keys.map(\.id) == ["k-shop"])
        } else {
            #expect(second.ending == nil && second.saved == .notThere)
        }
        // The one that is out is neither lost nor settled.
        #expect(scene.keys.lostIDs == (arrived ? ["k-shop"] : []) && scene.keys.finding == .unknown)
        #expect(scene.writes == [post, post])
        gate.open()
        await creation.value
        #expect(scene.keys.isMissingSome != arrived && !scene.keys.lostIDs.contains("k-new"))
    }

    @Test func withoutAFreshListNothingIsSent() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        scene.server.answer(list, 500)
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.saved == .nothing)
        #expect(form.problem == .serverFailure(status: 500))
        #expect(text(form.noticeTitle) == "The setup key was not created")
        #expect(form.attemptCount == 1)
    }

    @Test func anUnknownResultIsNeverRepeatedBlindly() async throws {
        let scene = try await SetupKeyScene()
        let (sheet, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer(list, 500, onceSent: post)
        await form.save()
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The setup key may have been created")
        #expect(scene.writes == [post])
        // The list says so once the form is gone.
        sheet.form = nil
        #expect(scene.keys.finding == .unknown)
        #expect(scene.keys.noticeCount == 1)
        // The next form does not know more, and does not send blindly either.
        await sheet.start(try scene.session)
        let second = try #require(sheet.form)
        second.name = "lab"
        await second.save()
        #expect(second.saved == .unknown)
        #expect(text(second.noticeTitle) == "The setup key may have been created")
        #expect(scene.writes == [post])
        // With an entry that could not be read it may be that one.
        scene.show(keyText(), "5")
        await second.save()
        #expect(second.saved == .unknown && scene.writes == [post])
        // The first one is there after all.
        scene.show(keyText(), keyText("k-first", name: "lab"))
        await second.save()
        guard case .found(let keys)? = second.ending else { Issue.record("not found"); return }
        #expect(keys.map(\.id) == ["k-first"])
        #expect(scene.writes == [post])
    }

    /// Cancel and a new form do not make the app forget the first try.
    @Test func aNewFormLooksForTheFirstKeyFirst() async throws {
        let scene = try await SetupKeyScene()
        let (sheet, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer(list, 500, onceSent: post)
        await form.save()
        sheet.form = nil
        scene.show(keyText("k-first", name: "lab"), keyText())
        await sheet.start(try scene.session)
        #expect(sheet.form == nil)
        #expect(scene.keys.lostKeys.map(\.id) == ["k-first"])
        #expect(scene.keys.finding == nil)
        #expect(scene.keys.noticeCount == 2)
        #expect(scene.keys.lostSentences(try scene.rights()).map(text) == [
            "The setup key “lab” is in the list now. It may be the new one that did not arrive. In that case nobody has seen it, and it cannot be shown any more.",
            "If nobody else made it, delete it and create a new one.",
        ])
        #expect(scene.writes == [post])
        // It stays until the key is gone, and stops nobody.
        await sheet.start(try scene.session)
        #expect(sheet.form != nil)
        scene.show(keyText())
        await scene.keys.load()
        #expect(scene.keys.lostKeys.isEmpty)
    }

    /// A slow server makes it after a list without it.
    @Test func aKeyThatTurnsUpLaterIsNamed() async throws {
        let scene = try await SetupKeyScene()
        let (sheet, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.timedOut))
        await form.save()
        #expect(form.saved == .notThere)
        #expect(text(form.noticeTitle) == "The setup key is not in the list so far")
        #expect(form.noticeSentences.map(text) == ["The server did not confirm it. A slow server can still create it, so Carnelian checks the list first if you save again."])
        sheet.form = nil
        #expect(scene.keys.finding == .notThere)
        #expect(scene.keys.noticeCount == 1)
        await scene.keys.load()
        #expect(scene.keys.finding == .notThere)
        scene.show(keyText(), keyText("k-late", name: "lab"))
        await scene.keys.load()
        #expect(scene.keys.finding == nil)
        #expect(scene.keys.lostKeys.map(\.id) == ["k-late"])
        #expect(scene.keys.noticeCount == 2)
    }

    /// Only the list right before sending has it, and after the no for the other key no list follows.
    @Test func aKeyThatTurnsUpBeforeARefusalOfAnotherFormIsNamed() async throws {
        let scene = try await SetupKeyScene()
        let (sheet, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        await form.save()
        sheet.form = nil
        await sheet.start(try scene.session)
        let second = try #require(sheet.form)
        second.name = "shop"
        scene.server.stopFailing(post)
        scene.server.answer(post, 422, #"{"message":"no more keys"}"#)
        scene.show(keyText(), keyText("k-late", name: "lab"))
        await second.save()
        #expect(second.ending == nil && scene.writes == [post, post])
        #expect(scene.keys.lostKeys.map(\.id) == ["k-late"])
    }

    /// The one that did arrive has the same name and is not lost. The one before can still come.
    @Test func theKeyOfTheSecondTryIsNotTheLostOne() async throws {
        let scene = try await SetupKeyScene(), gate = Gate()
        let (sheet, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        await form.save()
        scene.server.stopFailing(post)
        scene.server.answer(post, 200, created)
        gate.close()
        scene.server.hold(post, at: gate)
        let second = Task { await form.save() }
        await gate.waitForArrival()
        // The list has it before its own answer comes.
        scene.show(keyText(), keyText("k-new", name: "lab"))
        await scene.keys.load()
        gate.open()
        await second.value
        #expect(try secret(form).text == "MADE-UP-KEY")
        #expect(scene.keys.lostKeys.isEmpty)
        try secret(form).close()
        sheet.form = nil
        scene.show(keyText(), keyText("k-new", name: "lab"), keyText("k-late", name: "lab"))
        await scene.keys.load()
        #expect(scene.keys.lostKeys.map(\.id) == ["k-late"])
    }

    /// The app cannot tell which one it is.
    @Test func everyNewKeyWithTheNameIsShown() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer(list, 200, "[\(keyText("k-2", name: "lab")),\(keyText("k-1", name: "lab")),\(keyText())]", onceSent: post)
        await form.save()
        guard case .found(let keys)? = form.ending else { Issue.record("not found"); return }
        #expect(Set(keys.map(\.id)) == ["k-1", "k-2"])
        #expect(text(NewSetupKeyModel.foundText(keys, try scene.rights())) == "The server did not confirm the new key. These setup keys are new in the list, and one of them may be it. Carnelian did not get the key itself and cannot fetch it later.\n\nIf nobody else made it, delete it and create a new one.")
        #expect(scene.keys.lostKeys.count == 2)
    }

    /// Whoever unlocks starts without it, like without everything else.
    @Test func aLostKeyGoesWithTheLock() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer(list, 500, onceSent: post)
        await form.save()
        #expect(scene.keys.finding == .unknown)
        scene.peers.model.lock()
        #expect(scene.keys.finding == nil)
        #expect(scene.keys.lostKeys.isEmpty)
    }

    /// One of the groups is gone, or is called All by now. The standard text blames a proxy.
    @Test func aGroupThatIsGoneIsNamed() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        form.autoGroupIDs = ["g-lab", "g-servers"]
        scene.server.answer("GET /api/groups", 200, "[\(groupText("lab", []))]")
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.noticeSentences.map(text) == ["These groups are gone, are called All by now or could not be read, so they are no longer chosen: servers. Look at the choice before you save again."])
        #expect(form.autoGroupIDs == ["g-lab"])
        #expect(form.groups?.map(\.id) == ["g-lab"])
    }

    /// Without the groups the next try would make a key that has none.
    @Test func groupsThatCannotBeLoadedStayChosen() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        form.autoGroupIDs = ["g-lab", "g-servers"]
        scene.server.answer("GET /api/groups", 200, "{}")
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.autoGroupIDs == ["g-lab", "g-servers"])
        #expect(form.groups?.map(\.id) == ["g-lab", "g-servers"])
        #expect(form.noticeSentences.map(text) == ["Carnelian could not check the chosen groups, so it sent nothing. One of them may be gone. Look at the choice again."])
    }

    @Test func aRefusedKeyHasTheReason() async throws {
        let scene = try await SetupKeyScene()
        let (_, form) = try await sheet(scene)
        scene.server.answer(post, 422, #"{"message":"no more keys"}"#)
        await form.save()
        #expect(form.problem == .rejected(message: "no more keys"))
        #expect(form.hasNotice)
        #expect(form.noticeSentences.map(text) == [text(APIError.rejected(message: "no more keys").reasonForInvites.text)])
        #expect(form.quote == "“no more keys”")
        #expect(text(form.noticeTitle) == "The setup key was not created")
        #expect(form.canSave)
    }

    // MARK: Words

    @Test func aKeySaysWhatItCanDo() async throws {
        let scene = try await SetupKeyScene()
        let kind = ShownSecret.Kind.setupKey(name: "lab", expiresAt: nil), power = "Whoever has this key can add devices to your network."
        #expect(kind.purpose.map(text) == [power])
        #expect(ShownSecret.Kind.setupKey(name: "lab", expiresAt: .now).purpose.count == 2)
        #expect(text(kind.shareText) == power)
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        #expect(text(kind.wayBack(in: try scene.session)) == "If it gets lost, you need a new one. Somebody who may delete setup keys should delete the lost one.")
    }
}
