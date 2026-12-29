import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

private func list(_ entries: String...) throws -> PeerListModel { PeerListModel(list: try ModelList(raw: json("[\(entries.joined(separator: ","))]"))) }

private let expired = #","login_expired":true"#

struct PeerListModelTests {
    private func found(_ text: String, in model: PeerListModel) -> [String] {
        var model = model
        model.filter.text = text
        return model.visible.map(\.id)
    }

    @Test func searchFindsNameAddressAndDNSName() throws {
        let model = try list(
            #"{"id":"a","name":"Büro-NAS","ip":"100.64.0.7","ipv6":"fd00::7","dns_label":"office.example.net"}"#,
            #"{"id":"b","name":"router","ip":"100.64.1.8","extra_dns_labels":["gate.example.net"]}"#
        )
        #expect(found("nas", in: model) == ["a"])
        #expect(found("buro", in: model) == ["a"])
        #expect(found("100.64.0.7", in: model) == ["a"])
        #expect(found("fd00", in: model) == ["a"])
        #expect(found("office", in: model) == ["a"])
        #expect(found("gate.", in: model) == ["b"])
        #expect(found("example  buro ", in: model) == ["a"])
        #expect(found(" ", in: model) == ["a", "b"])
        #expect(found("printer", in: model).isEmpty)
    }

    @Test func filtersByStatusAndGroup() throws {
        var model = try list(
            peerText("a", name: "a"),
            #"{"id":"b","name":"b","connected":false,"login_expiration_enabled":true,"login_expired":true,"groups":[{"id":"g-lab","name":"lab"}]}"#,
            #"{"id":"c","name":"c","connected":false,"login_expiration_enabled":false,"login_expired":true}"#,
            #"{"id":"d","name":"d"}"#
        )
        func ids(_ status: PeerFilter.Status?, group: String? = nil) -> [String] {
            model.filter = PeerFilter(status: status, groupID: group)
            return model.visible.map(\.id).sorted()
        }
        #expect(ids(nil) == ["a", "b", "c", "d"])
        #expect(ids(.online) == ["a"])
        #expect(ids(.offline) == ["b", "c"])
        #expect(ids(.loginExpired) == ["b"])
        #expect(ids(nil, group: "g-lab") == ["b"])
        #expect(ids(.online, group: "g-lab").isEmpty)
        #expect([nil, .online, .offline, .loginExpired].map(model.count) == [4, 1, 2, 1])
        #expect(model.groups.map(\.displayName) == ["All", "lab", "servers"])
    }

    /// An upright iPad starts without the menu and its "Needs attention".
    @Test func expiredLoginsComeFirst() throws {
        let model = try list(
            peerText("a", name: "alpha"), peerText("b", name: "zeta", more: expired), peerText("c", name: "Beta"), #"{"id":"d","name":""}"#
        )
        #expect(model.visible.map(\.id) == ["b", "a", "c", "d"])
    }

    @Test func skippedEntriesAreMentioned() throws {
        #expect(try text(#require(list(peerText(), "5", #"{"name":"no id"}"#).list.skippedNote)) == "2 entries could not be read and are missing here.")
        #expect(try text(#require(list("5").list.skippedNote)) == "1 entry could not be read and is missing here.")
        #expect(try list(peerText()).list.skippedNote == nil)
    }
}

struct PeerRightsTests {
    private func user(_ rights: String) -> String { #"{"id":"user-one","permissions":{"modules":{\#(rights)}}}"# }

    @Test func noUpdateRightMeansNoEditButton() async throws {
        let scene = try await PeerScene(user: user(#""peers":{"read":true,"delete":true},"groups":{"read":true}"#))
        let rights = PeerRights(try scene.session)
        #expect(!rights.edits)
        #expect(rights.deletes)
    }

    @Test func readOnlyServerMeansNoEditButton() async throws {
        let scene = try await PeerScene()
        #expect(PeerRights(try scene.session).edits)
        #expect(PeerRights(try scene.session).deletes)
        try scene.model.setReadOnly(true, for: scene.home)
        #expect(!PeerRights(try scene.session).edits)
        #expect(!PeerRights(try scene.session).deletes)
    }

    @Test func groupsNeedTheirOwnRight() async throws {
        let rights = PeerRights(try await PeerScene(user: user(#""peers":{"read":true,"update":true},"groups":{"read":true}"#)).session)
        #expect(rights.changesPeers)
        #expect(!rights.changesGroups)
        #expect(!rights.deletes)
        #expect(!PeerRights(try await PeerScene(user: user(#""peers":{"read":true},"groups":{"update":true}"#)).session).edits)
    }

    /// An older server sends none.
    @Test func withoutAnyRightsThereIsNothingToChange() async throws {
        #expect(!PeerRights(try await PeerScene(user: userOne).session).edits)
    }
}

struct DeviceAddressTests {
    @Test(arguments: [
        ("100.64.0.1", "100.64.0.1/16", true), ("fd00::1", "FD00:0:0:0:0:0:0:1", true), ("fe80::1%utun3", "fe80::1/64", true),
        ("100.64.0.1", "100.64.0.10", false), ("fd00::1", "fd00::2", false),
    ])
    func addressesCompareByValue(_ one: String, _ other: String, _ isSame: Bool) {
        #expect((DeviceAddresses.normalized(one) == DeviceAddresses.normalized(other)) == isSame)
    }

    @Test(arguments: ["", "nas", "100.64.0", "1", "100.64.0.1.2", ":", "/24"]) func anythingElseIsNoAddress(_ text: String) {
        #expect(DeviceAddresses.normalized(text) == nil)
    }

    /// Every device has this one, a VPN not.
    @Test func theAddressesOfAnInterfaceAreFound() {
        #expect(DeviceAddresses.addresses(ofInterfaces: "lo").contains("127.0.0.1"))
        #expect(DeviceAddresses.addresses(ofInterfaces: "none").isEmpty)
    }

    /// The Mac under the simulator may have a VPN of its own, so only the form can be checked.
    @Test func theTunnelsOfThisDeviceAreReadable() {
        #expect(DeviceAddresses.tunnels().allSatisfy { DeviceAddresses.isIPv4($0) || $0.count == 32 })
    }
}
