import CryptoKit
import Foundation
@testable import NetBirdKit
import Security
import Testing

// Writes to the disposable server from Scripts/testserver/up.sh:
// CARNELIAN_TESTSERVER=build/testserver/env swift test --package-path Packages/NetBirdKit --filter LiveServerTests

private let environmentFile = ProcessInfo.processInfo.environment["CARNELIAN_TESTSERVER"]

private struct NotTheTestServer: Error {}

/// These tests change peers, groups, users, setup keys and policies, so they must never reach a real network.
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
    private let address: ServerAddress
    private let fingerprint: String
    private let client: APIClient
    private let peers: PeerRepository
    private let users: UserRepository

    init() throws {
        // A relative path counts from the top of the repository, the test process starts elsewhere.
        let root = URL(filePath: #filePath).appending(path: "../../../../../").standardizedFileURL
        let file = URL(filePath: try #require(environmentFile), relativeTo: root)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        let values = Dictionary(lines.compactMap { line -> (Substring, String)? in
            let parts = line.split(separator: "=", maxSplits: 1)
            return parts.count == 2 ? (parts[0], String(parts[1])) : nil
        }) { $1 }

        address = try testServerAddress(try #require(values["URL"]))
        let pem = try String(contentsOf: file.deletingLastPathComponent().appending(path: "server.crt"), encoding: .utf8)
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        let certificate = try #require(Data(base64Encoded: base64))
        fingerprint = Fingerprint.sha256(of: certificate)
        client = Self.client(.token(try #require(values["TOKEN"])), at: address, fingerprint)
        peers = PeerRepository(client: client)
        users = UserRepository(client: client)
    }

    private static func client(_ credential: Credential, at address: ServerAddress, _ fingerprint: String) -> APIClient {
        APIClient(
            address: address,
            credential: credential,
            isReadOnly: false,
            transport: URLSessionTransport(address: address, pinnedFingerprint: fingerprint)
        )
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

    // MARK: - Users

    /// Deletes what a test made, found by its unique name, and checks that nothing else changed.
    private func withoutTraces(_ name: String, _ body: () async throws -> Void) async throws {
        let usersBefore = try await users.users().items
        try await restoring(body) {
            // Not through the code under test.
            for (path, id) in try await traces(of: name) {
                _ = try await client.write(.delete, path + APIClient.pathComponent(id), body: nil)
            }
        }
        #expect(try await traces(of: name).isEmpty)
        #expect(try await users.users().items.map(\.raw) == usersBefore.map(\.raw))
    }

    /// Groups last, everything else keeps them from being deleted. The same goes for policies and posture checks.
    private func traces(of name: String) async throws -> [(path: String, id: String)] {
        var found: [(String, String)] = []
        for path in ["/api/policies", "/api/posture-checks", "/api/users", "/api/users/invites", "/api/setup-keys", "/api/groups"] {
            // Both apart from the `#require`, which would print a setup key with what is left of its secret.
            let entries = try await client.get(path).array
            for entry in try #require(entries) where entry["name"]?.string?.hasPrefix(name) == true {
                let id = entry.id
                found.append((path + "/", try #require(id)))
            }
        }
        return found
    }

    private func newGroup(_ name: String) async throws -> String {
        guard case .created(let group) = try await GroupRepository(client: client).create(name: name, peerIDs: [])
        else { throw NoAnswer() }
        return group.id
    }

    private struct NoAnswer: Error {}

    @Test func changesAServiceUserAndItsTokens() async throws {
        let name = "carnelian-live-" + UUID().uuidString
        try await withoutTraces(name) {
            let group = try await newGroup(name)
            guard case .created(let original) = try await users.createServiceUser(name: name, role: "user")
            else { throw NoAnswer() }
            #expect(original.isServiceUser == true)
            #expect(original.autoGroupIDs == [])

            // Somebody else blocks the user while the page is open.
            let blocked = try await users.save(original, edits: ["is_blocked": .bool(true)], overwrite: false)
            guard case .saved = blocked else { Issue.record("\(blocked)"); return }
            let saved = try await users.save(
                original,
                edits: ["role": .string("auditor"), "auto_groups": .array([.string(group), .string(group)])],
                overwrite: false
            )
            guard case .saved(let answer) = saved else { Issue.record("\(saved)"); return }
            #expect(answer.isBlocked == true)
            let current = try #require(await users.users().items.first { $0.id == original.id })
            #expect(current.role == "auditor")
            #expect(current.isBlocked == true)
            #expect(current.autoGroupIDs == [group])

            let stale = try await users.save(original, edits: ["role": .string("admin")], overwrite: false)
            guard case .conflict(let fields) = stale else { Issue.record("\(stale)"); return }
            #expect(fields.map(\.field) == ["role"])
            let refused = try await users.save(current, edits: ["role": .string("king")], overwrite: false)
            guard case .refused(.rejected) = refused else { Issue.record("\(refused)"); return }
            let free = try await users.save(current, edits: ["is_blocked": .bool(false)], overwrite: false)
            guard case .saved = free else { Issue.record("\(free)"); return }

            #expect(try await users.tokens(of: original.id).items.isEmpty)
            guard case .created((let token, let secret)) = try await users.createToken(for: original.id, name: "live", days: 3)
            else { throw NoAnswer() }
            let listed = try #require(await users.tokens(of: original.id).items.first)
            #expect(listed.id == token.id)
            #expect(listed.name == "live")
            let lifetime = try #require(listed.expiresAt).timeIntervalSince(try #require(listed.createdAt))
            #expect(abs(lifetime - 3 * 86_400) < 60)
            let own = UserRepository(client: Self.client(.token(secret.text), at: address, fingerprint))
            #expect(try await own.users().items.contains { $0.id == original.id })

            try await users.deleteToken(token.id, of: original.id)
            #expect(try await users.tokens(of: original.id).items.isEmpty)
            try await users.delete(id: original.id)
            #expect(try await !users.users().items.contains { $0.id == original.id })
        }
    }

    @Test func createsRenewsAndDeletesAnInvite() async throws {
        let name = "carnelian-live-" + UUID().uuidString
        try await withoutTraces(name) {
            let group = try await newGroup(name)
            let everyone = try #require(await peers.groups().items.first { $0.isAll }).id
            await #expect(throws: APIError.unexpectedResponse) {
                try await users.createInvite(name: name, email: name + "@example.com", role: "user", autoGroupIDs: [everyone], days: 3)
            }
            #expect(try await users.invites().items.allSatisfy { $0.name != name })

            guard case .created((let invite, let token)) = try await users
                .createInvite(name: name, email: name + "@example.com", role: "user", autoGroupIDs: [group], days: 3)
            else { throw NoAnswer() }
            let listed = try #require(await users.invites().items.first { $0.id == invite.id })
            #expect(listed.autoGroupIDs == [group])
            #expect(listed.isExpired == false)
            #expect(abs(try #require(listed.expiresAt).timeIntervalSinceNow - 3 * 86_400) < 300)

            guard case .created((let expiresAt, let next)) = try await users.renewInvite(id: invite.id, days: 30)
            else { throw NoAnswer() }
            // Compared out here, a failing #expect would print both.
            let isNewLink = next.text != token.text
            #expect(isNewLink)
            #expect(abs(try #require(expiresAt).timeIntervalSinceNow - 30 * 86_400) < 300)

            try await users.deleteInvite(id: invite.id)
            #expect(try await users.invites().items.allSatisfy { $0.id != invite.id })
        }
    }

    /// A deleted user who still has a login comes back as one who waits for approval. There is no other way to get one here.
    @Test func decidesAboutAUserAndChangesAPassword() async throws {
        let name = "carnelian-live-" + UUID().uuidString
        let email = name.lowercased() + "@example.com"
        try await withoutTraces(name) {
            guard case .created((let user, let password?)) = try await users
                .createUser(name: name, email: email, role: "user", autoGroupIDs: [])
            else { throw NoAnswer() }
            #expect(user.isServiceUser == false)
            // The built-in login sends no mail, so there is nothing to send again.
            await #expect(throws: APIError.notFound) { try await users.resendInvitation(id: user.id) }

            let login = try await browserLogin(email, password)
            let own = UserRepository(client: Self.client(login, at: address, fingerprint))
            let new = Secret("Nb1-" + UUID().uuidString)
            await #expect(throws: APIError.rejected(message: "failed to update password: current password is incorrect")) {
                try await own.changeOwnPassword(id: user.id, old: Secret("wrong"), new: new)
            }
            try await own.changeOwnPassword(id: user.id, old: password, new: new)
            _ = try await browserLogin(email, new)

            for approves in [true, false] {
                try await users.delete(id: user.id)
                await #expect(throws: APIError.forbidden) { try await own.users() }
                let pending = try #require(await users.users().items.first { $0.id == user.id })
                #expect(pending.isPending == true)
                await #expect(throws: APIError.unexpectedResponse) {
                    try await users.save(pending, edits: ["is_blocked": .bool(false)], overwrite: true)
                }
                if approves {
                    try await users.approve(id: user.id)
                    let approved = try #require(await users.users().items.first { $0.id == user.id })
                    #expect(approved.isPending == false)
                    #expect(approved.isBlocked == false)
                } else {
                    try await users.reject(id: user.id)
                    #expect(try await !users.users().items.contains { $0.id == user.id })
                }
            }
        }
    }

    // MARK: - Setup keys

    @Test func createsChangesRevokesAndDeletesASetupKey() async throws {
        let name = "carnelian-live-" + UUID().uuidString
        let keys = SetupKeyRepository(client: client)
        let before = try await keys.keys().items
        try await withoutTraces(name) {
            let group = try await newGroup(name)
            let everyone = try #require(await peers.groups().items.first { $0.isAll }).id
            var new = NewSetupKey(
                name: name, isReusable: true, days: 3, usageLimit: 5, autoGroupIDs: [everyone],
                isEphemeral: true, allowsExtraDNSLabels: true
            )
            await #expect(throws: APIError.unexpectedResponse) { try await keys.create(new) }
            #expect(try await keys.keys().items.allSatisfy { $0.name != name })

            new.autoGroupIDs = [group]
            guard case .created((let original, let secret)) = try await keys.create(new) else { throw NoAnswer() }
            // Compared out here, a failing #expect would print the key.
            let isWholeKey = secret.text.count == 36 && !secret.text.contains("*")
            #expect(isWholeKey)
            let listed = try #require(await keys.keys().items.first { $0.id == original.id })
            #expect(listed.isReusable == true)
            #expect(listed.usageLimit == 5)
            #expect(listed.usedTimes == 0)
            #expect(listed.lastUsed == nil)
            #expect(listed.isEphemeral == true)
            #expect(listed.allowsExtraDNSLabels == true)
            #expect(listed.state == "valid")
            #expect(listed.neverExpires == false)
            #expect(abs(try #require(listed.expiresAt).timeIntervalSinceNow - 3 * 86_400) < 300)
            #expect(listed.autoGroupIDs == [group])

            let emptied = try await keys.setGroups(listed, to: [], overwrite: false)
            guard case .saved(let empty) = emptied else { Issue.record("\(emptied)"); return }
            #expect(empty.autoGroupIDs == [])
            let filled = try await keys.setGroups(empty, to: [group], overwrite: false)
            guard case .saved = filled else { Issue.record("\(filled)"); return }

            // From the page as it was before the groups changed.
            let revoked = try await keys.revoke(empty)
            guard case .saved = revoked else { Issue.record("\(revoked)"); return }
            let after = try #require(await keys.keys().items.first { $0.id == original.id })
            #expect(after.isRevoked == true)
            #expect(after.isValid == false)
            #expect(after.state == "revoked")
            #expect(after.autoGroupIDs == [group])
            await #expect(throws: APIError.unexpectedResponse) { try await keys.setGroups(after, to: [], overwrite: true) }

            try await keys.delete(id: original.id)
            await #expect(throws: APIError.notFound) { try await keys.revoke(after) }

            new = NewSetupKey(
                name: name, isReusable: false, days: nil, usageLimit: nil, autoGroupIDs: [],
                isEphemeral: false, allowsExtraDNSLabels: false
            )
            guard case .created((let oneOff, _)) = try await keys.create(new) else { throw NoAnswer() }
            #expect(oneOff.isReusable == false)
            #expect(oneOff.usageLimit == 1)
            #expect(oneOff.neverExpires == true)
            #expect(oneOff.expiresAt == nil)
            try await keys.delete(id: oneOff.id)
        }
        #expect(try await keys.keys().items.map(\.raw) == before.map(\.raw))
    }

    // MARK: - Policies

    /// The groups are empty, so nobody gets access from this.
    @Test func createsChangesSwitchesAndDeletesPolicies() async throws {
        let name = "carnelian-live-" + UUID().uuidString
        let policies = PolicyRepository(client: client)
        let before = try await policies.policies().items
        let checksBefore = try await policies.postureChecks().items

        /// Saves and compares with what the server has afterwards.
        func save(_ policy: Policy, _ change: (inout PolicyDraft) -> Void) async throws -> Policy {
            var draft = try #require(PolicyDraft(policy))
            change(&draft)
            let outcome = try await policies.save(policy, draft: draft, overwriting: [])
            guard case .saved = outcome else { Issue.record("\(outcome)"); throw NoAnswer() }
            let stored = try await policies.policy(id: policy.id)
            #expect(try #require(PolicyDraft(stored)).isSame(as: draft.sent))
            return stored
        }
        func create(_ draft: PolicyDraft) async throws -> Policy {
            let outcome = try await policies.create(draft)
            guard case .created(let policy) = outcome else { Issue.record("\(outcome)"); throw NoAnswer() }
            #expect(policy.rules?.count == 1)
            return try await policies.policy(id: policy.id)
        }

        try await withoutTraces(name) {
            let one = try await newGroup(name), two = try await newGroup(name + "-two"), gone = try await newGroup(name + "-gone")
            try await GroupRepository(client: client).delete(id: gone)
            let check = try #require(await client.write(.post, "/api/posture-checks", body: .object([
                "name": .string(name), "description": .string(""),
                "checks": .object(["nb_version_check": .object(["min_version": .string("0.50.0")])]),
            ])).id)
            var new = PolicyDraft()
            (new.name, new.source, new.destination) = (name, .groups([one]), .groups([two]))

            // TCP, one way, with a posture check.
            var tcp = new
            (tcp.protocolName, tcp.isBidirectional, tcp.postureCheckIDs) = ("tcp", false, [check])
            tcp.ports = [PortRange(start: 443, end: 443), PortRange(start: 80, end: 80)]
            for (missing, side, checks) in [
                (.groups([gone]), .groups([one, gone]), []), (.postureChecks([gone]), .groups([one]), [check, gone]),
            ] as [(MissingReference, PolicyDraft.Side, Set<String>)] {
                var draft = tcp
                (draft.source, draft.postureCheckIDs) = (side, checks)
                await #expect(throws: PolicyWriteError.missing(missing)) { try await policies.create(draft) }
            }
            #expect(try await policies.policies().items.allSatisfy { $0.name != name })
            let first = try await create(tcp)
            #expect(first.rules?.first?.ports == ["80", "443"])
            #expect(first.rules?.first?.portRanges == [])
            #expect(try #require(PolicyDraft(first)).isSame(as: tcp))

            // A range among the ports, then none at all.
            let ranged = try await save(first) { $0.ports.append(PortRange(start: 1000, end: 2000)) }
            #expect(ranged.rules?.first?.ports == [])
            #expect(ranged.rules?.first?.portRanges?.count == 3)
            #expect(ranged.postureCheckIDs == [check])
            var stale = try #require(PolicyDraft(first))
            stale.ports = []
            let conflict = try await policies.save(first, draft: stale, overwriting: [])
            guard case .conflict(let fields) = conflict else { Issue.record("\(conflict)"); return }
            #expect(fields.map(\.field) == ["ports"])
            var bad = try #require(PolicyDraft(ranged))
            bad.destination = .groups([two, gone])
            await #expect(throws: PolicyWriteError.missing(.groups([gone]))) { try await policies.save(ranged, draft: bad, overwriting: []) }
            #expect(try await policies.policy(id: first.id).raw == ranged.raw)
            let icmp = try await save(ranged) { $0.protocolName = "icmp" }
            #expect(icmp.rules?.first?.portRanges == [])

            // Off and on, with everything else as it was. Not on as the page had it at first.
            for isOn in [false, true] {
                if isOn {
                    let old = try await policies.setEnabled(first, to: true)
                    guard case .conflict(let fields) = old else { Issue.record("\(old)"); return }
                    #expect(fields.map(\.field) == ["enabled", "ports", "protocol"])
                }
                let switched = try await policies.setEnabled(isOn ? policies.policy(id: first.id) : first, to: isOn)
                guard case .saved(let policy) = switched else { Issue.record("\(switched)"); return }
                #expect(policy.isEnabled == isOn)
                #expect(policy.rules?.first?.isEnabled == isOn)
            }
            #expect(try await policies.policy(id: first.id).raw == icmp.raw)

            // SSH: limited, a second source, one leaves, full, another protocol.
            var ssh = new
            (ssh.name, ssh.protocolName, ssh.ssh) = (name + "-ssh", PolicyDraft.sshProtocol, .limited([one: ["root"]]))
            let limited = try await create(ssh)
            #expect(limited.rules?.first?.ports == ["22"])
            #expect(limited.rules?.first?.authorizedGroups == [one: ["root"]])
            let both = try await save(limited) { ($0.source, $0.ssh) = (.groups([one, two]), .limited([one: ["root"], two: []])) }
            #expect(both.rules?.first?.authorizedGroups == [one: ["root"], two: []])
            let left = try await save(both) { $0.source = .groups([two]) }
            #expect(left.rules?.first?.authorizedGroups == [two: []])
            let full = try await save(left) { $0.ssh = .full }
            #expect(full.rules?.first?.authorizedGroups == [:])
            let again = try await save(full) { $0.ssh = .limited([two: ["deploy"]]) }
            let other = try await save(again) { $0.protocolName = "udp" }
            #expect(other.rules?.first?.authorizedGroups == [:])
            #expect(other.rules?.first?.ports == ["22"])

            // A peer as the destination, then a group in its place.
            let peer = try #require(await peers.peers().items.first { $0.name == "peer-one" })
            var direct = new
            (direct.name, direct.destination) = (name + "-peer", .resource(id: peer.id, type: "peer"))
            let toPeer = try await create(direct)
            #expect(toPeer.rules?.first?.destinationResource == Resource(id: peer.id, type: "peer"))
            let renamed = try await save(toPeer) { $0.description = "live" }
            #expect(renamed.rules?.first?.raw["description"] == .string("live"))
            let toGroup = try await save(renamed) { $0.destination = .groups([two]) }
            #expect(toGroup.rules?.first?.destinationResource == nil)

            for policy in [first, limited, toPeer] {
                try await policies.delete(id: policy.id)
                await #expect(throws: APIError.notFound) { try await policies.policy(id: policy.id) }
            }
        }
        #expect(try await policies.policies().items.map(\.raw) == before.map(\.raw))
        #expect(try await policies.postureChecks().items.map(\.raw) == checksBefore.map(\.raw))
    }

    /// The server binds such a policy to one user and does not show it. Any PUT would remove that.
    /// Nobody has the private key of the new peer, so nobody gets in.
    @Test func refusesToWriteTemporaryAccess() async throws {
        let policies = PolicyRepository(client: client)
        let policiesBefore = try await policies.policies().items
        let peersBefore = Set(try await peers.peers().items.map(\.id))
        let groupsBefore = try await peers.groups().items.map(\.raw)
        let target = try #require(await peers.peers().items.first { $0.name == "peer-one" }).id

        try await restoring {
            let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            _ = try await client.write(.post, "/api/peers/" + APIClient.pathComponent(target) + "/temporary-access", body: .object([
                "name": .string("carnelian-live-temp"), "wg_pub_key": .string(key), "rules": .array([.string("netbird-ssh/22")]),
            ]))
            let old = Set(policiesBefore.map(\.id))
            let policy = try #require(await policies.policies().items.first { !old.contains($0.id) })
            let rule = try #require(policy.rules?.first)
            #expect(rule.protocolName == PolicyDraft.sshProtocol)
            #expect(rule.sourceResource?.type == "peer")
            // Looks like full access.
            #expect(rule.authorizedGroups == [:])
            #expect(rule.raw.object?.keys.contains { $0.lowercased().contains("user") } == false)

            #expect(PolicyDraft(policy) == nil)
            await #expect(throws: PolicyWriteError.notRepresentable) { try await policies.setEnabled(policy, to: false) }
            await #expect(throws: PolicyWriteError.notRepresentable) {
                try await policies.save(policy, draft: PolicyDraft(), overwriting: [])
            }
            #expect(try await policies.policy(id: policy.id).raw == policy.raw)
        } restore: {
            // Deleting the peer may take its policies along.
            for id in Set(try await peers.peers().items.map(\.id)).subtracting(peersBefore) { try await peers.delete(id: id) }
            let old = Set(policiesBefore.map(\.id))
            for policy in try await policies.policies().items where !old.contains(policy.id) { try await policies.delete(id: policy.id) }
        }
        #expect(Set(try await peers.peers().items.map(\.id)) == peersBefore)
        #expect(try await peers.groups().items.map(\.raw) == groupsBefore)
        #expect(try await policies.policies().items.map(\.raw) == policiesBefore.map(\.raw))
    }

    // MARK: - Login pages

    /// Walks the pages of the built-in login the way a browser does.
    private func browserLogin(_ email: String, _ password: Secret) async throws -> Credential {
        let redirect = "http://localhost:53000/"
        let verifier = UUID().uuidString + UUID().uuidString
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        let session = URLSession(configuration: .ephemeral, delegate: LoginPages(fingerprint: fingerprint), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var page = try #require(URL(string: address.origin + "/oauth2/auth?" + Self.form([
            "client_id": "netbird-cli", "redirect_uri": redirect, "response_type": "code", "scope": "openid profile email",
            "state": "s", "code_challenge": challenge, "code_challenge_method": "S256",
        ])))
        var request = URLRequest(url: page)
        for _ in 0..<8 {
            let (_, answer) = try await session.data(for: request)
            let response = try #require(answer as? HTTPURLResponse)
            if let location = response.value(forHTTPHeaderField: "Location") {
                page = try #require(URL(string: location, relativeTo: page)).absoluteURL
                if page.absoluteString.hasPrefix(redirect) {
                    let query = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems
                    let code = try #require(query?.first { $0.name == "code" }?.value)
                    return try await token(for: code, verifier, redirect, session)
                }
                request = URLRequest(url: page)
            } else {
                // The form comes again for a wrong password, the loop ends that.
                request = Self.post(["login": email, "password": password.text], to: page)
            }
            // The next request can carry the password.
            guard address.isOrigin(of: page) else { throw NotTheTestServer() }
        }
        throw NoAnswer()
    }

    private func token(for code: String, _ verifier: String, _ redirect: String, _ session: URLSession) async throws -> Credential {
        let (data, _) = try await session.data(for: Self.post([
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "client_id": "netbird-cli",
            "code_verifier": verifier,
        ], to: try #require(URL(string: address.origin + "/oauth2/token"))))
        let token = try JSONDecoder().decode(JSONValue.self, from: data)["access_token"]?.string
        return .bearer(try #require(token))
    }

    private static func form(_ fields: [String: String]) -> String {
        fields.map { "\($0)=\(APIClient.pathComponent($1))" }.joined(separator: "&")
    }

    private static func post(_ fields: [String: String], to url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(form(fields).utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }
}

/// Accepts only the certificate of the test server and leaves redirects to the caller.
/// With completion handlers, the async versions crash the compiler of Xcode 27.3.
private final class LoginPages: NSObject, URLSessionTaskDelegate {
    private let fingerprint: String

    init(fingerprint: String) {
        self.fingerprint = fingerprint
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              Fingerprint.sha256(of: SecCertificateCopyData(leaf) as Data) == fingerprint
        else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
