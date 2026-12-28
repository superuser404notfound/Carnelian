import Foundation
import NetBirdKit
import Testing

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func group(_ text: String) throws -> NetBirdGroup {
    try #require(NetBirdGroup(raw: json(text)))
}

private func policies(_ rules: String..., enabled: String = "true") throws -> [Policy] {
    try rules.enumerated().map { index, rule in
        try #require(Policy(raw: json(#"{"id":"x\#(index)","name":"policy \#(index)","enabled":\#(enabled),"rules":\#(rule)}"#)))
    }
}

private func impactOnP1(_ policies: [Policy]) throws -> PeerImpact {
    impact(
        ofRemoving: try #require(Peer(raw: json(#"{"id":"p1"}"#))),
        groups: [
            try group(#"{"id":"g1","name":"servers","peers":[{"id":"p1"}]}"#),
            try group(#"{"id":"g2","name":"phones","peers":[{"id":"p2"}]}"#),
            try group(#"{"id":"g3","name":"broken","peers":[{"id":"p2"},{"name":"no id"}]}"#),
            try group(#"{"id":"gAll","name":"All","peers":[{"id":"p1"},{"id":"p2"}]}"#),
        ],
        policies: policies
    )
}

@Test func impactCountsOnlyEnabledPolicies() throws {
    let rule = #"[{"enabled":true,"sources":[{"id":"g1"}],"destinations":[{"id":"g2"}]}]"#
    let result = try impactOnP1(policies(rule) + policies(rule, enabled: "false"))

    #expect(result == PeerImpact(groupNames: ["servers", "All"], policyNames: ["policy 0"], unreadablePolicies: 0, unreadableGroups: 1))
}

@Test func impactNeedsAnEnabledRule() throws {
    let result = try impactOnP1(policies(
        #"[{"enabled":false,"sources":[{"id":"g1"}]},{"enabled":true,"sources":[{"id":"g2"}]}]"#,
        #"[{"enabled":false,"sources":[{"id":"g1"}]},{"enabled":true,"destinations":[{"id":"gAll"}]}]"#
    ))
    #expect(result.policyNames == ["policy 1"])
    #expect(result.unreadablePolicies == 0)
}

@Test func impactSeesThePeerAsResource() throws {
    let result = try impactOnP1(policies(
        #"[{"enabled":true,"sources":[{"id":"g2"}],"destinationResource":{"id":"p1","type":"peer"}}]"#,
        #"[{"enabled":true,"sourceResource":{"id":"p1","type":"peer"},"destinations":[{"id":"g2"}]}]"#,
        #"[{"enabled":true,"sourceResource":{"id":"p2","type":"peer"},"destinations":[{"id":"g2"}]}]"#
    ))
    #expect(result.policyNames == ["policy 0", "policy 1"])
    #expect(result.unreadablePolicies == 0)
}

@Test(arguments: [
    "7",
    #"[{"enabled":true,"sources":[{"name":"no id"}],"destinations":[{"id":"g2"}]}]"#,
    #"[{"enabled":true,"sources":[{"id":"g2"}],"destinations":"All"}]"#,
    #"[{"enabled":true,"sources":[{"id":"g2"}],"destinationResource":{"type":"peer"}}]"#,
    #"[{"sources":[{"id":"g1"}],"destinations":[{"id":"g2"}]}]"#,
    // Whether the peer is in g3 cannot be read, and nobody loaded g9.
    #"[{"enabled":true,"sources":[{"id":"g3"}],"destinations":[{"id":"g2"}]}]"#,
    #"[{"enabled":true,"sources":[{"id":"g9"}],"destinations":[{"id":"g2"}]}]"#,
])
func unreadablePolicyIsCounted(_ rules: String) throws {
    let result = try impactOnP1(policies(rules))
    #expect(result.policyNames == [])
    #expect(result.unreadablePolicies == 1)
}

@Test func policyWithUnknownStateIsUnreadable() throws {
    let result = try impactOnP1(policies(
        #"[{"enabled":true,"sources":[{"id":"g1"}]}]"#, #"[{"enabled":true,"sources":[{"id":"g2"}]}]"#,
        enabled: "null"
    ))
    #expect(result.policyNames == [])
    #expect(result.unreadablePolicies == 1)
}

@Test func attachedPolicyIsNotAlsoUnreadable() throws {
    let result = try impactOnP1(policies(#"[{"enabled":true,"sources":[{"id":"g1"}],"destinations":7}]"#))
    #expect(result.policyNames == ["policy 0"])
    #expect(result.unreadablePolicies == 0)
}

@Test func switchedOffPolicyIsNeverUnreadable() throws {
    #expect(try impactOnP1(policies("7", enabled: "false")).unreadablePolicies == 0)
}

@Test func namelessEntriesShowTheirID() throws {
    let result = impact(
        ofRemoving: try #require(Peer(raw: json(#"{"id":"p1"}"#))),
        groups: [try group(#"{"id":"g1","peers":[{"id":"p1"}]}"#)],
        policies: [try #require(Policy(raw: json(#"{"id":"x","enabled":true,"rules":[{"enabled":true,"sources":[{"id":"g1"}]}]}"#)))]
    )
    #expect(result == PeerImpact(groupNames: ["g1"], policyNames: ["x"], unreadablePolicies: 0, unreadableGroups: 0))
}

@Test(arguments: [
    #"{"id":"g1","peers":"all"}"#,
    #"{"id":"g1"}"#,
    #"{"id":"g1","peers":null}"#,
    #"{"id":"g1","peers":[{"id":"p2"}],"peers_count":2}"#,
])
func groupThatMayHoldThePeerIsUnreadable(_ text: String) throws {
    let policy = try policies(#"[{"enabled":true,"sources":[{"id":"g1"}]}]"#)
    let result = impact(ofRemoving: try #require(Peer(raw: json(#"{"id":"p1"}"#))), groups: [try group(text)], policies: policy)
    #expect(result == PeerImpact(groupNames: [], policyNames: [], unreadablePolicies: 1, unreadableGroups: 1))
}

@Test func peerInAShortenedListIsStillAttached() throws {
    let result = impact(
        ofRemoving: try #require(Peer(raw: json(#"{"id":"p1"}"#))),
        groups: [try group(#"{"id":"g1","name":"servers","peers":[{"id":"p1"}],"peers_count":2}"#)],
        policies: try policies(#"[{"enabled":true,"sources":[{"id":"g1"}]}]"#)
    )
    #expect(result == PeerImpact(groupNames: ["servers"], policyNames: ["policy 0"], unreadablePolicies: 0, unreadableGroups: 1))
}

// MARK: - Leaving groups

@Test func leavingCountsThePoliciesOfThoseGroupsOnly() throws {
    let result = impact(ofLeaving: ["g1"], policies: try policies(
        #"[{"enabled":true,"sources":[{"id":"g1"}],"destinations":[{"id":"g2"}]}]"#,
        #"[{"enabled":true,"sources":[{"id":"g2"}],"destinations":[{"id":"g9"}]}]"#,
        // What names the peer itself still counts after it has left.
        #"[{"enabled":true,"sources":[{"id":"g2"}],"destinationResource":{"id":"p1","type":"peer"}}]"#,
        #"[{"enabled":true,"sources":[{"name":"no id"}],"destinations":[{"id":"g2"}]}]"#
    ))
    #expect(result == PeerImpact(groupNames: [], policyNames: ["policy 0"], unreadablePolicies: 1, unreadableGroups: 0))
}
