import Foundation
import NetBirdKit
import Testing

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func fixture(_ name: String) throws -> [JSONValue] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try JSONDecoder().decode([JSONValue].self, from: Data(contentsOf: url))
}

// MARK: - Merge

@Test func unrelatedChangeByOthersIsKept() throws {
    let result = ObjectMerge.apply(
        edits: ["name": .string("B")],
        original: try json(#"{"name":"A","ssh_enabled":false}"#),
        current: try json(#"{"name":"A","ssh_enabled":true,"x_future":1}"#)
    )
    #expect(result == .ready(try json(#"{"name":"B","ssh_enabled":true,"x_future":1}"#)))
}

@Test func sameFieldChangedElsewhereAsks() throws {
    let result = ObjectMerge.apply(
        edits: ["name": .string("B")],
        original: try json(#"{"name":"A"}"#),
        current: try json(#"{"name":"C"}"#)
    )
    #expect(result == .conflict([FieldConflict(field: "name", mine: .string("B"), theirs: .string("C"))]))
}

@Test func everyConflictIsListed() throws {
    let result = ObjectMerge.apply(
        edits: ["ssh_enabled": .bool(true), "name": .string("B"), "ip": .string("100.64.0.9")],
        original: try json(#"{"name":"A","ssh_enabled":false,"ip":"100.64.0.1"}"#),
        current: try json(#"{"name":"C","ip":"100.64.0.1"}"#)
    )
    #expect(result == .conflict([
        FieldConflict(field: "name", mine: .string("B"), theirs: .string("C")),
        FieldConflict(field: "ssh_enabled", mine: .bool(true), theirs: nil),
    ]))
}

@Test func sameValueIsNoConflict() throws {
    let current = try json(#"{"name":"B","ssh_enabled":true}"#)
    let result = ObjectMerge.apply(
        edits: ["name": .string("B")],
        original: try json(#"{"name":"A","ssh_enabled":false}"#),
        current: current
    )
    #expect(result == .ready(current))
}

@Test func fieldEditedBackIsNoEdit() throws {
    let current = try json(#"{"name":"C"}"#)
    let result = ObjectMerge.apply(edits: ["name": .string("A")], original: try json(#"{"name":"A"}"#), current: current)
    #expect(result == .ready(current))
}

@Test func missingAndNullAreTheSame() throws {
    let current = try json(#"{"name":"A"}"#)
    #expect(ObjectMerge.apply(edits: ["ipv6": .null], original: current, current: current) == .ready(current))
}

@Test(arguments: ["peers", "auto_groups", "source_posture_checks"])
func orderOfIDsIsNoChange(_ field: String) throws {
    let result = ObjectMerge.apply(
        edits: [field: try json(#"["a","b","c"]"#)],
        original: .object([field: try json(#"["a","b"]"#)]),
        current: .object([field: try json(#"["b","a"]"#)])
    )
    #expect(result == .ready(.object([field: try json(#"["a","b","c"]"#)])))
}

@Test func otherListsKeepTheirOrder() throws {
    let result = ObjectMerge.apply(
        edits: ["x_list": try json(#"["a","b","c"]"#)],
        original: try json(#"{"x_list":["a","b"]}"#),
        current: try json(#"{"x_list":["b","a"]}"#)
    )
    #expect(result == .conflict([
        FieldConflict(field: "x_list", mine: try json(#"["a","b","c"]"#), theirs: try json(#"["b","a"]"#)),
    ]))
}

@Test func renamedMemberIsNoConflict() throws {
    // An edit holds IDs, an answer holds objects whose name and counts change on their own.
    let result = ObjectMerge.apply(
        edits: ["peers": try json(#"["p1","p2"]"#)],
        original: try json(#"{"peers":[{"id":"p1","name":"old"}]}"#),
        current: try json(#"{"peers":[{"id":"p1","name":"new"}]}"#)
    )
    #expect(result == .ready(try json(#"{"peers":["p1","p2"]}"#)))
}

@Test func addedMemberIsAConflict() throws {
    let theirs = try json(#"[{"id":"p1"},{"id":"p9"}]"#)
    let result = ObjectMerge.apply(
        edits: ["peers": try json(#"["p1","p2"]"#)],
        original: try json(#"{"peers":[{"id":"p1"}]}"#),
        current: .object(["peers": theirs])
    )
    #expect(result == .conflict([FieldConflict(field: "peers", mine: try json(#"["p1","p2"]"#), theirs: theirs)]))
}

@Test func resourceTypeCounts() throws {
    let theirs = try json(#"[{"id":"r1","type":"subnet"}]"#)
    let result = ObjectMerge.apply(
        edits: ["resources": .array([])],
        original: try json(#"{"resources":[{"id":"r1","type":"host"}]}"#),
        current: .object(["resources": theirs])
    )
    #expect(result == .conflict([FieldConflict(field: "resources", mine: .array([]), theirs: theirs)]))
}

@Test func unreadableMemberIsNotOverlooked() throws {
    let theirs = try json(#"[{"id":"p1"},{"name":"no id"}]"#)
    let result = ObjectMerge.apply(
        edits: ["peers": .array([])],
        original: try json(#"{"peers":[{"id":"p1"}]}"#),
        current: .object(["peers": theirs])
    )
    #expect(result == .conflict([FieldConflict(field: "peers", mine: .array([]), theirs: theirs)]))
}

@Test(arguments: [JSONValue.null, .array([]), .string("x")])
func editsAreNotLostWithoutAnObject(_ current: JSONValue) throws {
    let original = try json(#"{"name":"A","ssh_enabled":false}"#)
    let result = ObjectMerge.apply(
        edits: ["ssh_enabled": .bool(true), "name": .string("B")], original: original, current: current
    )
    #expect(result == .conflict([
        FieldConflict(field: "name", mine: .string("B"), theirs: nil),
        FieldConflict(field: "ssh_enabled", mine: .bool(true), theirs: nil),
    ]))
}

// MARK: - Request shapes

@Test func peerRequestShape() throws {
    guard case .object(var peer) = try #require(try fixture("peers").first) else { Issue.record("No object"); return }
    peer["x_future"] = .array([.int(1)])
    peer["approval_required"] = .bool(true)
    peer["disapproval_reason"] = .string("x")

    #expect(RequestShape.peer.request(from: .object(peer)) == .object([
        "name": .string("peer-one"),
        "ssh_enabled": .bool(false),
        "login_expiration_enabled": .bool(false),
        "inactivity_expiration_enabled": .bool(false),
        "ip": .string("100.64.0.1"),
        "ipv6": .string("2001:db8::1"),
        "x_future": .array([.int(1)]),
    ]))
}

@Test func groupRequestShape() throws {
    let group = try json("""
    {"id":"g1","name":"lab","issued":"api","peers_count":2,"resources_count":1,"x_future":{"a":null},
     "peers":[{"id":"p1","name":"one"},{"id":"p2","name":"two"}],"resources":[{"id":"r1","type":"host"}]}
    """)
    #expect(RequestShape.group.request(from: group) == (try json("""
    {"name":"lab","x_future":{"a":null},"peers":["p1","p2"],"resources":[{"id":"r1","type":"host"}]}
    """)))
}

@Test func emptyGroupListsStayInTheRequest() throws {
    let group = try json(#"{"id":"g1","name":"lab","peers":null,"resources":null}"#)
    #expect(RequestShape.group.request(from: group) == (try json(#"{"name":"lab","peers":[],"resources":[]}"#)))
}

@Test func unreadableMemberStaysInTheRequest() throws {
    // The server then refuses the request. Leaving the entry out would remove the member.
    let group = try json(#"{"id":"g1","name":"lab","peers":[{"id":"p1"},{"name":"no id"}],"resources":[]}"#)
    #expect(RequestShape.group.request(from: group)["peers"] == (try json(#"["p1",{"name":"no id"}]"#)))
}

@Test func policyRequestShape() throws {
    let policy = try json("""
    {"id":"p1","name":"web","source_posture_checks":["c1"],"x_future":7,"rules":[
     {"id":"p1","sources":[{"id":"a","name":"n"},{"name":"no id"}],"destinations":null,"x_rule":8},
     {"sources":null,"sourceResource":{"id":"r","type":"host"},"destinations":[],"destinationResource":null}]}
    """)
    // Null without a resource is refused, an empty list would let nobody in.
    #expect(RequestShape.policy.request(from: policy) == (try json("""
    {"name":"web","source_posture_checks":["c1"],"x_future":7,"rules":[
     {"id":"p1","sources":["a",{"name":"no id"}],"destinations":null,"x_rule":8},
     {"sourceResource":{"id":"r","type":"host"},"destinations":[],"destinationResource":null}]}
    """)))
}
