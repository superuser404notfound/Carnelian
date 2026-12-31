import Foundation
import NetBirdKit
import Testing

/// What a form learns before it sends a policy.
@Suite struct PolicyChangeTests {
    private let web = PolicyText().with { $0.ports = #"["80"]"# }

    private func change(_ mine: (inout PolicyDraft) -> Void, onto now: PolicyText? = nil) throws -> PolicyChange {
        var draft = try web.draft
        mine(&draft)
        return try #require(PolicyChange(draft, from: web.policy, onto: (now ?? web).policy))
    }

    @Test func theNameGoesOntoWhatIsThereNow() throws {
        let now = web.with { ($0.ports, $0.description) = (#"["443"]"#, "new") }
        let change = try change({ $0.name = "shop" }, onto: now)
        #expect(change.conflicts.isEmpty)
        #expect(change.before == (try now.draft))
        var expected = try now.draft
        expected.name = "shop"
        #expect(change.after == expected)
    }

    @Test func aPolicyThatBecomesSSHGetsItsPort() throws {
        let change = try change { $0.protocolName = PolicyDraft.sshProtocol }
        #expect(change.after.ports == [PortRange(start: 22, end: 22)])
    }

    @Test func theirSidesCanBeTaken() throws {
        let now = web.with { ($0.ports, $0.sources) = (#"["443"]"#, PolicyText.groups("a", "c")) }
        let change = try change({ $0.source = .groups(["a", "d"]) }, onto: now)
        #expect(change.conflicts.map(\.field) == ["ports", "sources"])
        #expect(change.after.source == .groups(["a", "d"]))
        #expect(change.after.ports == [PortRange(start: 80, end: 80)])
        let mixed = change.taking(["ports"])
        #expect(mixed.source == .groups(["a", "d"]))
        #expect(mixed.ports == [PortRange(start: 443, end: 443)])
        #expect(change.taking(["ports", "sources"]).isSame(as: change.before))
    }

    @Test func aChangeIsThereAsLongAsOnePartOfItIs() throws {
        let change = try change { ($0.name, $0.description) = ("shop", "mine") }
        #expect(change.isPartly(in: change.after) && !change.isPartly(in: change.before))
        #expect(change.isPartly(in: try web.with { ($0.ports, $0.description) = (#"["443"]"#, "mine") }.draft))
        #expect(!change.isPartly(in: try web.with { ($0.ports, $0.description) = (#"["443"]"#, "theirs") }.draft))
        // Without a change nothing of it can be there.
        #expect(!(try self.change { _ in }).isPartly(in: try web.draft))
    }

    @Test func whatCannotBeWrittenIsNoChange() throws {
        #expect(PolicyChange(try web.draft, from: try web.policy, onto: try PolicyText.temporary.policy) == nil)
        #expect(PolicyChange(try web.draft, from: try PolicyText.temporary.policy, onto: try web.policy) == nil)
    }
}
