import Foundation
import NetBirdKit
import SwiftUI
import Synchronization
import Testing
@testable import Carnelian

private func permissions(_ text: String?) throws -> Permissions {
    let user = CurrentUser(raw: try json(#"{"id":"u"\#(text.map { #","permissions":\#($0)"# } ?? "")}"#))
    return try #require(user).permissions
}

private let all = """
    {"modules":{\(["peers", "users", "groups", "policies", "setup_keys"]
        .map { #""\#($0)":{"create":true,"read":true,"update":true,"delete":true}"# }.joined(separator: ","))}}
    """

private func peers(_ entries: String...) throws -> [Peer] {
    try entries.enumerated().map { try #require(Peer(raw: try json("{\"id\":\"p\($0)\",\($1)}"))) }
}

struct AreaTests {
    private func areas(_ text: String?) throws -> [Area] { visibleAreas(for: try permissions(text)).flatMap(\.areas) }

    @Test func onlyBuiltAreasShow() throws {
        #expect(try areas(all) == [.peers, .users, .groups, .policies, .setupKeys])
    }

    @Test func orderFollowsTheWeb() {
        #expect(Area.allCases.starts(with: [.peers, .users, .groups, .policies]))
    }

    /// The menu has the names of the dashboard. Inside a page these two are ordinary words.
    @Test(arguments: Bundle.main.localizations.filter { $0 != "Base" && $0 != "en" }) func groupsAndUsersAreTranslatedInAPage(language: String) throws {
        let texts = try #require(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
        for area in [Area.users, .groups] {
            #expect(texts.localizedString(forKey: area.title.key, value: nil, table: nil) == text(area.title))
            #expect(![area.titleInPage.key, text(area.title)].contains(texts.localizedString(forKey: area.titleInPage.key, value: nil, table: nil)))
            #expect(text(area.titleInPage) == text(area.title))
        }
        #expect([Area.peers, .policies, .setupKeys].allSatisfy { $0.titleInPage.key == $0.title.key })
    }

    @Test func deniedAreaIsHidden() throws {
        #expect(try areas(#"{"modules":{"peers":{"create":true,"read":false,"update":true,"delete":true}}}"#).isEmpty)
    }

    @Test(arguments: [#"{"modules":{}}"#, "{}", #"{"modules":{"routes":{"read":true}}}"#])
    func aMissingModuleIsNotPermitted(_ text: String) throws {
        #expect(try areas(text).isEmpty)
    }

    /// An older server. It may still say no to a request.
    @Test func withoutAnyPermissionsTheAreasAreReadOnly() throws {
        #expect(try areas(nil) == [.peers, .users, .groups, .policies, .setupKeys])
        #expect(try !permissions(nil).allows(.update, Area.peers.module))
    }

    @Test func noSectionIsEmpty() throws {
        #expect(try visibleAreas(for: permissions(all)).allSatisfy { !$0.areas.isEmpty })
    }
}

struct NeedsAttentionTests {
    @Test func expiredLoginsNeedAttention() throws {
        let items = NeedsAttention.expired(try peers(
            #""name":"laptop","login_expiration_enabled":true,"login_expired":true"#,
            #""name":"router","login_expiration_enabled":false,"login_expired":true"#,
            #""name":"phone","login_expiration_enabled":true,"login_expired":false"#
        ))
        #expect(items.map(\.name) == ["laptop"])
        #expect(items.map(\.target) == [.peer("p0")])
    }

    /// Only this field counts. The status can say "active", and somebody who is blocked waits for nothing.
    @Test func pendingUsersNeedAttention() throws {
        let users = try ModelList<User>(raw: json("[\(userText("a", name: "Zoe", isPending: true)),\(userText("b", isBlocked: true)),\(userText("c", name: "Ann", status: "blocked", isPending: true, isBlocked: true)),\(userText("d", status: "invited"))]"))
        let items = NeedsAttention.waiting(users.items)
        #expect(items.map(\.name) == ["Ann", "Zoe"])
        #expect(items.map(\.target) == [.user("c"), .user("a")])
    }

    /// More of them would push the areas out of sight.
    @Test(arguments: [(0, false), (1, false), (2, false), (3, true), (40, true)]) func threeWaitingUsersBecomeOneRow(_ count: Int, _ isFolded: Bool) throws {
        let entries = (0..<count).map { userText("u\($0)", name: "User \($0)", isPending: true) } + [userText("in", name: "Ann")]
        let users = try ModelList<User>(raw: json("[\(entries.joined(separator: ","))]")).items
        #expect(NeedsAttention.waitingRows(users, isOld: false) == (isFolded ? .folded(count) : .each(NeedsAttention.waiting(users))))
    }

    /// After a failed reload the row stays, but an old number could be wrong.
    @Test func anOldListFoldsWithoutANumber() throws {
        let users = try ModelList<User>(raw: json("[\(["a", "b", "c"].map { userText($0, isPending: true) }.joined(separator: ","))]")).items
        #expect(NeedsAttention.waitingRows(users, isOld: true) == .folded(nil))
        #expect(NeedsAttention.waitingRows(Array(users.prefix(2)), isOld: true) == .each(NeedsAttention.waiting(Array(users.prefix(2)))))
    }

    /// The same for peers and setup keys.
    @Test(arguments: [(3, false, AttentionRest.none), (3, true, .none), (5, false, .more(2)), (5, true, .more(nil))])
    func anOldListIsShortenedWithoutANumber(_ count: Int, _ isOld: Bool, _ rest: AttentionRest) {
        let items = (0..<count).map { AttentionItem(target: .peer("p\($0)"), name: "Peer \($0)") }
        #expect(NeedsAttention.rest(of: items, isOld: isOld) == rest)
    }

    /// The one row leads to all of them. Only somebody who is in that list stays open next to it.
    @Test(arguments: [("ann", false), ("zoe", true), ("gone", false)]) func theFoldedRowOpensAllWhoWait(_ old: String, _ stays: Bool) throws {
        let users = try ModelList<User>(raw: json("[\(userText("ann")),\(userText("zoe", isPending: true))]"))
        var place = MenuPlace(area: .users)
        place.open(.user(old))
        place.path = [.peer("p1")]
        place.openWaiting(nil, in: users)
        #expect(place.selection == (stays ? .user("zoe") : nil) && place.path.isEmpty)
        #expect(place.area == .users && place.userFilter.status == .pending && place.userFilter.kind == .people && place.column == .content)
        // Without a list nobody is in it.
        place.open(.user("zoe"))
        place.openWaiting(nil, in: nil)
        #expect(place.selection == nil)
    }

    @Test func theLastRowOfAShortenedKindDoesTheSame() throws {
        let peers = try ModelList<Peer>(raw: json(#"[{"id":"in","login_expiration_enabled":true,"login_expired":true},{"id":"out"}]"#))
        let keys = try ModelList<SetupKey>(raw: json("[\(keyText("in")),\(keyText("out", state: "expired"))]"))
        var place = MenuPlace(area: .peers)
        for (id, stays) in [("in", true), ("out", false)] {
            place.open(.peer(id))
            place.openExpired(nil, in: peers)
            #expect(place.selection == (stays ? .peer(id) : nil))
            place.open(.setupKey(id))
            place.openExpiring(nil, in: keys)
            #expect(place.selection == (stays ? .setupKey(id) : nil))
        }
        // What was open in another area waits there, as always.
        place.open(.group("g"))
        place.openExpired(nil, in: peers)
        #expect(place.selection == .group("g"))
    }

    @Test func aFoldedRowKeepsNothingOld() {
        var place = MenuPlace(area: .peers)
        place.openWaiting(nil, in: nil)
        #expect(place.area == .users && place.selection == nil && place.userFilter.status == .pending && place.userFilter.kind == .people && place.column == .content)
    }

    @Test func soonExpiringKeysNeedAttention() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func key(_ id: String, _ days: Double, state: String = "valid", isRevoked: Bool = false) -> String {
            keyText(id, name: id, state: state, expires: now.addingTimeInterval(days * 86_400).formatted(.iso8601), isRevoked: isRevoked)
        }
        let keys = try ModelList<SetupKey>(raw: json("""
            [\(key("inside", 2.99)),\(key("tomorrow", 1)),\(key("outside", 3.01)),\(key("default", Double(NewSetupKeyModel.defaultDays))),\(key("over", -1)),\(key("full", 2, state: "overused")),\
            \(key("off", 2, state: "revoked", isRevoked: true)),\(keyText("never", expires: "0001-01-01T00:00:00Z")),{"id":"bare","state":"valid"}]
            """))
        let items = NeedsAttention.expiring(keys.items, now: now)
        #expect(items.map(\.name) == ["tomorrow", "inside"])
        #expect(items.map(\.target) == [.setupKey("tomorrow"), .setupKey("inside")])
    }

    @Test func nothingToDoShowsNoBlock() throws {
        #expect(NeedsAttention.expired([]).isEmpty)
        #expect(NeedsAttention.waiting([]).isEmpty)
        #expect(NeedsAttention.waiting([try user()]).isEmpty)
        #expect(NeedsAttention.expired(try peers(#""name":"laptop""#)).isEmpty)
    }

    @Test func aPeerWithoutANameShowsItsID() throws {
        let items = NeedsAttention.expired(try peers(#""login_expiration_enabled":true,"login_expired":true"#))
        #expect(items.map(\.name) == ["p0"])
    }
}

struct SessionReadsTests {
    /// The end of the session comes after the read was asked for, but before it got its turn.
    @Test func aQueuedReadDoesNotStartAfterTheEnd() async {
        let reads = SessionReads()
        let hasStarted = Mutex(false)
        // The main actor takes them in this order, and the read itself queues up behind both.
        let answer = Task {
            await reads.run { () async throws(APIError) in hasStarted.withLock { $0 = true } }
        }
        let end = Task { reads.end() }
        await end.value
        #expect(await answer.value == nil)
        #expect(!hasStarted.withLock { $0 })
    }

    /// The answer to a read from before says nothing about the login now, however late it comes.
    @Test func onlyALaterReadEndsARefusal() async {
        let reads = SessionReads(), gate = Gate()
        gate.close()
        let old = Task { await reads.run { () async throws(APIError) in await gate.pass() } }
        await gate.waitForArrival()
        _ = await reads.run { () async throws(APIError) in throw .unauthorized }
        #expect(reads.isRefused)
        gate.open()
        _ = await old.value
        #expect(reads.isRefused)
        _ = await reads.run { () async throws(APIError) in }
        #expect(!reads.isRefused)
    }
}

struct BreakPointTests {
    @Test func addressesBreakAfterTheirParts() {
        let text = "https://nb.example.com:8443".withBreakPoints
        #expect(text.split(separator: "\u{200B}").map(String.init) == ["https://", "nb.", "example.", "com:", "8443"])
    }

    @Test(arguments: ["Home lab", "", "Büro 2", "St. Pauli", "end."]) func ordinaryNamesStayAsTheyAre(_ name: String) {
        #expect(name.withBreakPoints == name)
    }
}

@Suite struct MenuPlaceTests {
    /// The list can delete it too, whatever lies on top of its page by then.
    @Test func aDeletedPolicyTakesOnlyItsOwnPages() {
        var place = MenuPlace(area: .policies)
        place.open(.policy("x1"))
        var isClosed = place.close(deleted: .policy("x1"))
        #expect(isClosed && place.selection == nil)
        place.open(.policy("x1"))
        place.path = [.group("g"), .policy("x1"), .peer("p")]
        isClosed = place.close(deleted: .policy("x1"))
        #expect(!isClosed)
        #expect(place.path == [.group("g")] && place.selection == .policy("x1"))
        // The page below says the same a moment later.
        isClosed = place.close(deleted: .policy("x1"))
        #expect(!isClosed && place.path == [.group("g")])
        place.open(.group("g"))
        place.path = [.policy("x1")]
        isClosed = place.close(deleted: .policy("x1"))
        #expect(!isClosed && place.path.isEmpty && place.selection == .group("g"))
    }

    /// The filter goes with the area, what was open stays for the way back.
    @Test func aPolicyOpensAndItsFilterDoesNotStay() {
        var place = MenuPlace(area: .policies)
        place.policyFilter = PolicyFilter(status: .off, text: "old")
        place.open(.policy("x1"))
        #expect(place.selection == .policy("x1") && place.column == .detail)
        #expect(place.policyFilter == PolicyFilter(status: .off, text: "old"))
        place.open(.groups)
        place.open(.policies)
        #expect(place.policyFilter == PolicyFilter() && place.selection == .policy("x1") && place.column == .content)
    }

    @Test func anExpiringKeyOpensNextToTheValidOnes() {
        var place = MenuPlace(area: .peers)
        place.setupKeyFilter.text = "old"
        place.openExpiring("k1", in: nil)
        #expect(place.area == .setupKeys)
        #expect(place.setupKeyFilter == SetupKeyFilter(status: .valid))
        #expect(place.selection == .setupKey("k1"))
        #expect(place.column == .detail)
        place.openExpiring(nil, in: nil)
        #expect(place.column == .content)
        #expect(place.setupKeyFilter == SetupKeyFilter(status: .valid))
    }

    /// The filter could hide it, and what was open before would lie on top of it.
    @Test func aNewKeyOpensItsPage() {
        var place = MenuPlace(area: .setupKeys)
        place.setupKeyFilter = SetupKeyFilter(status: .revoked, text: "old")
        place.selection = .setupKey("k-old")
        place.path = [.group("g-lab")]
        place.open(newSetupKey: "k-new")
        #expect(place.setupKeyFilter == SetupKeyFilter())
        #expect(place.selection == .setupKey("k-new"))
        #expect(place.path.isEmpty)
        #expect(place.column == .detail)
    }

    @Test func aNewPolicyIsSelectedAfterwards() {
        var place = MenuPlace(area: .policies)
        place.policyFilter = PolicyFilter(status: .off, text: "old")
        place.selection = .policy("x-old")
        place.path = [.group("g-lab")]
        place.open(newPolicy: "x-new")
        #expect(place.policyFilter == PolicyFilter())
        #expect(place.selection == .policy("x-new") && place.path.isEmpty && place.column == .detail)
    }

    @Test func theOtherAttentionRowsKeepTheirLists() {
        var place = MenuPlace(area: nil)
        place.openWaiting("u1", in: nil)
        #expect(place.area == .users && place.selection == .user("u1") && place.userFilter.status == .pending)
        place.openExpired("p1", in: nil)
        #expect(place.area == .peers && place.selection == .peer("p1") && place.filter.status == .loginExpired && place.userFilter == UserFilter())
    }
}
