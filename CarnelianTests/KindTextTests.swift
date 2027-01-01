import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

/// A peer, a group and a user have different genders in most languages. One text for all of them cannot be translated.
@Suite(.timeLimit(.minutes(1)))
struct KindTextTests {
    private func check(_ texts: [(noun: String, text: LocalizedStringResource)]) {
        for (noun, resource) in texts { #expect(text(resource).contains(noun), "\(noun): \(text(resource))") }
        #expect(Set(texts.map { text($0.text) }).count == texts.count)
    }

    @Test func aMissingEntryIsNamedByItsKind() {
        check([
            ("this peer", PeerView.isHidden), ("this group", GroupView.isHidden), ("this policy", PolicyView.isHidden),
            ("this setup key", SetupKeyView.isHidden), ("this user", UserView.isHidden),
        ])
        check([
            ("this group", GroupView.isUnreadable), ("this policy", PolicyView.isUnreadable), ("this setup key", SetupKeyView.isUnreadable), ("this user", UserView.isUnreadable),
        ])
    }

    @Test func aLostSecretIsNamedByItsKind() {
        check([("access token", TokensModel.mayBeLost("x")), ("setup key", SetupKeyStore.mayBeLost("x"))])
    }

    /// Eight languages have another word for the name of a person than for the name of a thing. A service user is no person.
    @Test func aPersonHasANameOfTheirOwn() throws {
        #expect(NewUserView.nameTitle(isServiceUser: true).key == "Name")
        #expect(NewUserView.nameTitle(isServiceUser: false).key == "Name of a person")
        #expect(text(NewUserView.nameTitle(isServiceUser: false)) == "Name")
        let czech = try #require(Bundle.main.path(forResource: "cs", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(["Name", "Name of a person"].map { czech.localizedString(forKey: $0, value: nil, table: nil) } == ["Název", "Jméno"])
    }

    @Test func everyQuestionNamesTheKind() throws {
        let peer = try peer(peerText(name: "x"))
        let group = try #require(NetBirdGroup(raw: json(groupText("x", ["p1"]))))
        let user = try #require(User(raw: json(userText(name: "x"))))
        let peers = UserPeers(of: user, list: nil, isCurrent: true, ownAddresses: [])
        check([
            ("the peer “x”", PeerQuestions.delete(peer, surroundings: PeerSurroundings(), ownAddresses: []) {}.title),
            ("the group “x”", GroupQuestions.delete(group, isCurrent: true, invites: nil) {}.title),
            ("the user “x”", UserQuestions.delete(user, peers: peers) {}.title),
        ])
        check([
            ("the peer “x”", PeerQuestions.save(peer, risks: PeerQuestions.Risks(), surroundings: PeerSurroundings(), isThisDevice: false) {}.title),
            ("the group “x”", GroupQuestions.save(group, leaving: [], isLeftEmpty: false, policies: nil, isThisDevice: false) {}.title),
            ("the user “x”", UserQuestions.save(
                user, risks: UserQuestions.Risks(), removed: UserQuestions.RemovedGroups(names: [], hasAll: false, goneCount: 0), movesPeers: nil, peers: peers
            ) {}.title),
        ])
    }
}
