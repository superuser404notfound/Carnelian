import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

nonisolated func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

/// One peer as the server sends it. `more` starts with a comma.
nonisolated func peerText(_ id: String = "p1", name: String = "nas", ssh: Bool = true, groups: [String] = ["All", "servers"], ip: String = "100.64.0.1", ipv6: String? = "fd00::1", more: String = "") -> String {
    let groups = groups.map { #"{"id":"g-\#($0)","name":"\#($0)"}"# }.joined(separator: ",")
    return """
        {"id":"\(id)","name":"\(name)","ip":"\(ip)"\(ipv6.map { #","ipv6":"\#($0)""# } ?? ""),"dns_label":"\(name).example.net","os":"Linux","connected":true,\
        "ssh_enabled":\(ssh),"login_expiration_enabled":true,"inactivity_expiration_enabled":false,"groups":[\(groups)]\(more)}
        """
}

/// `more` starts with a comma, `id` is for a second group with the same name.
nonisolated func groupText(_ name: String, _ members: [String], count: Int? = nil, id: String? = nil, more: String = "") -> String {
    let peers = members.map { #"{"id":"\#($0)","name":"n"}"# }.joined(separator: ",")
    return #"{"id":"\#(id ?? "g-\(name)")","name":"\#(name)","peers_count":\#(count ?? members.count),"peers":[\#(peers)],"resources":[],"resources_count":0\#(more)}"#
}

/// A policy from one group to itself.
nonisolated func policyText(_ name: String, group: String) -> String {
    #"{"id":"x-\#(name)","name":"\#(name)","enabled":true,"rules":[{"enabled":true,"sources":[{"id":"g-\#(group)"}],"destinations":[{"id":"g-\#(group)"}]}]}"#
}

func peer(_ text: String = peerText()) throws -> Peer { try #require(Peer(raw: json(text))) }
func policyList(_ entries: String...) throws -> ModelList<Policy> { try ModelList(raw: json("[\(entries.joined(separator: ","))]")) }
func text(_ resource: LocalizedStringResource) -> String { String(localized: resource).replacing("\u{200B}", with: "") }

nonisolated let userWithAllRights = """
    {"id":"user-one","permissions":{"modules":{\(["peers", "users", "groups", "policies", "setup_keys"]
        .map { #""\#($0)":{"create":true,"read":true,"update":true,"delete":true}"# }.joined(separator: ","))}}}
    """

/// An open server for the screens of the peers.
final class PeerScene {
    let app: TestApp
    let home: ServerRecord
    let server = FakeServer()
    let model: AppModel

    init(user: String = userWithAllRights) async throws {
        home = try homeServer()
        app = try TestApp([home])
        server.answer("GET /api/users/current", 200, user)
        model = AppModel(
            servers: app.list, credentials: app.credentials, authenticator: app.authenticator,
            transport: { [server] in server.transport(for: $0, pin: nil) }, defaults: app.defaults, keychain: app.keychain, changes: app.changes,
            now: { [clock = app.clock] in clock.now }
        )
        await model.unlock()
        show(peerText())
        server.answer("GET /api/groups", 200, "[\(groupText("All", ["p1", "p2"])),\(groupText("servers", ["p1"])),\(groupText("lab", ["p2"]))]")
        server.answer("GET /api/policies", 200, "[\(policyText("web", group: "servers"))]")
    }

    /// The peers from now on, in the list and one by one.
    func show(_ peers: String...) {
        server.answer("GET /api/peers", 200, "[\(peers.joined(separator: ","))]")
        for peer in peers {
            if let id = (try? json(peer)).flatMap(Peer.init)?.id { server.answer("GET /api/peers/\(id)", 200, peer) }
        }
    }

    var session: ServerSession {
        get throws {
            guard case .ready(let session) = model.phase else { throw APIError.unexpectedResponse }
            return session
        }
    }

    /// The page of a peer, with the list loaded.
    func page(_ id: String = "p1", ownAddresses: Set<String> = []) async throws -> (PeerDetailModel, PeerStore) {
        let session = try session
        let store = PeerStore(session: session)
        await store.load()
        return (PeerDetailModel(id: id, peers: store, session: session) { ownAddresses }, store)
    }

    var writes: [String] { server.lines.filter { !$0.hasPrefix("GET") } }
}

private func homeServer() throws -> ServerRecord { try server("home") }
