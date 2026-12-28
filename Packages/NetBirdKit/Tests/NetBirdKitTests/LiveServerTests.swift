import Foundation
@testable import NetBirdKit
import Testing

// Writes to the disposable server from Scripts/testserver/up.sh:
// CARNELIAN_TESTSERVER=build/testserver/env swift test --package-path Packages/NetBirdKit --filter LiveServerTests

private let environmentFile = ProcessInfo.processInfo.environment["CARNELIAN_TESTSERVER"]

private struct NotTheTestServer: Error {}

/// These tests rename peers and change groups, so they must never reach a real network.
private func testServerAddress(_ text: String) throws -> ServerAddress {
    let address = try ServerAddress(parsing: text)
    guard address.host == "localhost" else { throw NotTheTestServer() }
    return address
}

@Test(arguments: [
    "https://nb.example.com", "https://127.0.0.1:8443", "https://localhost.example.com", "https://localhost@nb.example.com",
])
func liveTestsRefuseOtherServers(_ url: String) {
    #expect(throws: (any Error).self) { try testServerAddress(url) }
}

@Suite(.serialized, .enabled(if: environmentFile != nil, "They change the disposable server. Set CARNELIAN_TESTSERVER, see the top of this file."))
struct LiveServerTests {
    private let client: APIClient
    private let peers: PeerRepository

    init() throws {
        // A relative path counts from the top of the repository, the test process starts elsewhere.
        let root = URL(filePath: #filePath).appending(path: "../../../../../").standardizedFileURL
        let file = URL(filePath: try #require(environmentFile), relativeTo: root)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        let values = Dictionary(lines.compactMap { line -> (Substring, String)? in
            let parts = line.split(separator: "=", maxSplits: 1)
            return parts.count == 2 ? (parts[0], String(parts[1])) : nil
        }) { $1 }

        let address = try testServerAddress(try #require(values["URL"]))
        let pem = try String(contentsOf: file.deletingLastPathComponent().appending(path: "server.crt"), encoding: .utf8)
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        let certificate = try #require(Data(base64Encoded: base64))
        client = APIClient(
            address: address,
            credential: Credential.token(try #require(values["TOKEN"])),
            isReadOnly: false,
            transport: URLSessionTransport(address: address, pinnedFingerprint: Fingerprint.sha256(of: certificate))
        )
        peers = PeerRepository(client: client)
    }

    /// Runs `restore` also after a failure.
    private func restoring(_ body: () async throws -> Void, restore: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            try await restore()
            throw error
        }
        try await restore()
    }

    private func members(of groupID: String) async throws -> Set<String> {
        let group = NetBirdGroup(raw: try await client.get("/api/groups/" + APIClient.pathComponent(groupID)))
        return Set(try #require(group?.peerIDs))
    }

    @Test func savesAPeerOnTopOfItsCurrentState() async throws {
        let all = try await peers.peers().items
        let before = try #require(all.first { $0.name == "peer-one" })
        let isSSHEnabled = before.isSSHEnabled == true

        try await restoring {
            // Somebody else switches SSH while the user has the peer open.
            let switched = try await peers.save(before, edits: ["ssh_enabled": .bool(!isSSHEnabled)], overwrite: false)
            guard case .saved = switched else { Issue.record("\(switched)"); return }

            let renamed = try await peers.save(before, edits: ["name": .string("carnelian-live")], overwrite: false)
            guard case .saved = renamed else { Issue.record("\(renamed)"); return }
            let after = try await peers.peer(id: before.id)
            #expect(after.name == "carnelian-live")
            #expect(after.isSSHEnabled == !isSSHEnabled)
            #expect(after.ip == before.ip)
            #expect(after.ipv6 == before.ipv6)
            #expect(after.groups == before.groups)

            let stale = try await peers.save(before, edits: ["name": .string("carnelian-stale")], overwrite: false)
            guard case .conflict(let fields) = stale else { Issue.record("\(stale)"); return }
            #expect(fields.map(\.field) == ["name"])
            #expect(try await peers.peer(id: before.id).name == "carnelian-live")
        } restore: {
            // Not through the code under test.
            guard case .object(var body) = RequestShape.peer.request(from: before.raw) else { return }
            body["ip"] = nil
            body["ipv6"] = nil
            _ = try await client.write(.put, "/api/peers/" + APIClient.pathComponent(before.id), body: .object(body))
        }

        let restored = try await peers.peer(id: before.id)
        #expect(RequestShape.peer.request(from: restored.raw) == RequestShape.peer.request(from: before.raw))
        #expect(restored.dnsLabel == before.dnsLabel)
        #expect(restored.groups == before.groups)
    }

    @Test func changesTheGroupsOfAPeer() async throws {
        let all = try await peers.peers().items
        let one = try #require(all.first { $0.name == "peer-one" }).id
        let two = try #require(all.first { $0.name == "peer-two" }).id
        let groups = try await ModelList<NetBirdGroup>(raw: client.get("/api/groups")).items
        let everyone = try #require(groups.first { $0.isAll })
        // A group of its own, no policy uses it.
        let name = "carnelian-live-" + UUID().uuidString

        try await restoring {
            let created = try await client.write(.post, "/api/groups", body: .object([
                "name": .string(name), "peers": .array([.string(one)]),
            ]))
            let id = try #require(created.id)

            #expect(try await peers.setGroups(peerID: two, from: [], to: [id])
                == GroupChangeResult(changed: [id], failed: []))
            #expect(try await members(of: id) == [one, two])

            #expect(try await peers.setGroups(peerID: two, from: [], to: [id])
                == GroupChangeResult(changed: [], failed: []))

            #expect(try await peers.setGroups(peerID: one, from: [id, everyone.id], to: [])
                == GroupChangeResult(changed: [id], failed: [everyone.id]))
            #expect(try await members(of: id) == [two])
            #expect(try await members(of: everyone.id).isSuperset(of: [one, two]))

            #expect(try await peers.setGroups(peerID: two, from: [id], to: [])
                == GroupChangeResult(changed: [id], failed: []))
            #expect(try await members(of: id) == [])
        } restore: {
            for group in try await ModelList<NetBirdGroup>(raw: client.get("/api/groups")).items where group.name == name {
                _ = try await client.write(.delete, "/api/groups/" + APIClient.pathComponent(group.id), body: nil)
            }
        }

        let after = try await ModelList<NetBirdGroup>(raw: client.get("/api/groups")).items
        #expect(Set(after.map(\.id)) == Set(groups.map(\.id)))
        #expect(Set(after.first { $0.isAll }?.peerIDs ?? []) == Set(everyone.peerIDs ?? []))
    }
}
