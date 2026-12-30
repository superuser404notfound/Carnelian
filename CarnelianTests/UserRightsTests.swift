import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

/// One user as the server sends it. `more` starts with a comma and wins over what is before it.
nonisolated func userText(
    _ id: String = "u-kim", name: String = "Kim", role: String = "user", status: String = "active", groups: [String] = [],
    isPending: Bool = false, isBlocked: Bool = false, isService: Bool = false, isCurrent: Bool = false
) -> String {
    let groups = groups.map { "\"\($0)\"" }.joined(separator: ",")
    return """
        {"id":"\(id)","name":"\(name)","email":"\(isService ? "" : "\(id)@example.com")","role":"\(role)","status":"\(status)","auto_groups":[\(groups)],\
        "is_blocked":\(isBlocked),"pending_approval":\(isPending),"is_service_user":\(isService),"is_current":\(isCurrent),"last_login":"0001-01-01T00:00:00Z"}
        """
}

nonisolated let meText = userText("user-one", name: "Ada", role: "owner", isCurrent: true)
func user(_ text: String = userText()) throws -> User { try #require(User(raw: json(text))) }

private let everyRole = ["owner", "admin", "network_admin", "auditor", "user"]

@Suite(.timeLimit(.minutes(1)))
struct UserRightsTests {
    private func session(_ operations: String = #""read":true,"create":true,"update":true,"delete":true"#, tokens: String = #""read":true"#) async throws -> ServerSession {
        try await PeerScene(user: #"{"id":"user-one","permissions":{"modules":{"users":{\#(operations)},"pats":{\#(tokens)}}}}"#).session
    }

    @Test func nobodyEditsTheOwnRole() async throws {
        let session = try await session()
        for role in ["owner", "admin"] {
            let me = try user(userText("user-one", role: role, isCurrent: true))
            let rights = UserRights(me, me: me, session: session)
            #expect(rights.edits)
            #expect(!rights.changesRole)
            #expect(!rights.blocks)
            #expect(!rights.deletes)
        }
    }

    @Test func onlyAnOwnerOffersOwner() async throws {
        let (kim, owner, admin) = (try user(), try user(meText), try user(userText("user-one", role: "admin", isCurrent: true)))
        #expect(UserRole.offered(for: kim, isServiceUser: false, me: owner) == everyRole)
        #expect(UserRole.offered(for: kim, isServiceUser: false, me: admin) == Array(everyRole.dropFirst()))
        #expect(UserRole.offered(for: kim, isServiceUser: false, me: nil) == Array(everyRole.dropFirst()))
        // The server takes no new user as owner either.
        #expect(UserRole.offered(for: nil, isServiceUser: false, me: owner) == Array(everyRole.dropFirst()))
        // And nobody but an owner takes the role away.
        let boss = try user(userText("u-boss", role: "owner"))
        let session = try await session()
        #expect(!UserRights(boss, me: admin, session: session).changesRole)
        #expect(UserRights(boss, me: owner, session: session).changesRole)
        #expect(UserRights(kim, me: admin, session: session).changesRole)
    }

    @Test func aServiceUserIsNeverOwner() async throws {
        let (runner, me) = (try user(userText("s", isService: true)), try user(meText))
        #expect(UserRole.offered(for: runner, isServiceUser: true, me: me) == Array(everyRole.dropFirst()))
        // Not offered in the dashboard either.
        #expect(!UserRights(runner, me: me, session: try await session()).blocks)
        #expect(UserRights(runner, me: me, session: try await session()).deletes)
    }

    @Test func aPendingUserHasOnlyTwoActions() async throws {
        let session = try await session()
        let me = try user(meText)
        // The status says "active" for some of them.
        for text in [userText(status: "blocked", isPending: true, isBlocked: true), userText(status: "active", isPending: true), userText(status: "invited", isPending: true)] {
            let kim = try user(text)
            #expect(kim.state == .pending)
            let rights = UserRights(kim, me: me, session: session)
            #expect(rights.decides && rights.rejects)
            #expect(!rights.edits && !rights.changesRole && !rights.blocks && !rights.deletes && !rights.invites && !rights.readsTokens)
        }
        let kim = UserRights(try user(), me: me, session: session)
        #expect(!kim.decides && !kim.rejects)
        #expect(kim.edits && kim.changesRole && kim.blocks && kim.deletes)
    }

    /// An older or newer server may leave the field out. Then nobody is known to wait.
    @Test func withoutTheFieldNobodyWaits() async throws {
        let bare = userText(isBlocked: true).replacing(#""pending_approval":false,"#, with: "")
        let kim = try user(bare)
        #expect(kim.isPending == nil)
        #expect(kim.state == .blocked)
        let rights = UserRights(kim, me: try user(meText), session: try await session())
        #expect(!rights.decides && !rights.rejects)
        #expect(rights.edits && rights.blocks && rights.deletes)
    }

    @Test func rejectingNeedsTheRightToDelete() async throws {
        let kim = try user(userText(isPending: true))
        let session = try await session(#""read":true,"update":true"#)
        let rights = UserRights(kim, me: try user(meText), session: session)
        #expect(rights.decides)
        #expect(!rights.rejects)
        let none = UserRights(kim, me: try user(meText), session: try await self.session(#""read":true,"delete":true"#))
        #expect(!none.decides)
        #expect(none.rejects)
    }

    /// Ada gave the owner role to Kim. The permissions of the session are still those of an owner.
    @Test func rightsFollowATransferredRole() async throws {
        let scene = try await UserScene()
        #expect(scene.users.me?.role == "owner")
        let kim = try #require(scene.users.list?.items.first { $0.id == "u-kim" })
        #expect(UserRights(kim, me: scene.users.me, session: scene.session).blocks)
        scene.show(userText("user-one", name: "Ada", role: "admin", isCurrent: true), userText(role: "owner"), userText("u-bo", name: "Bo"))
        await scene.users.load()
        let (owner, bo) = (try #require(scene.page().user), try #require(scene.page("u-bo").user))
        let rights = UserRights(owner, me: scene.users.me, session: scene.session)
        #expect(!rights.changesRole && !rights.blocks && !rights.deletes)
        #expect(!UserRole.offered(for: bo, isServiceUser: false, me: scene.users.me).contains("owner"))
    }

    @Test func theOwnerCannotBeBlocked() async throws {
        let rights = UserRights(try user(userText(role: "owner")), me: try user(userText("user-one", role: "admin", isCurrent: true)), session: try await session())
        #expect(!rights.blocks)
        #expect(!rights.deletes)
        // Their groups can be changed.
        #expect(rights.edits)
    }

    /// Without the own entry nobody knows what would hit the user of the app.
    @Test func withoutTheOwnEntryLittleIsOffered() async throws {
        let session = try await session()
        let rights = UserRights(try user(), me: nil, session: session)
        #expect(!rights.changesRole && !rights.blocks && !rights.deletes && !rights.readsTokens)
        #expect(rights.edits)
        let waiting = UserRights(try user(userText(isPending: true)), me: nil, session: session)
        #expect(waiting.decides && waiting.rejects)
    }

    @Test func whatIsMissingCannotBeSaved() async throws {
        let kim = try user(#"{"id":"u-kim","name":"Kim","role":"user","auto_groups":[]}"#)
        let rights = UserRights(kim, me: try user(meText), session: try await session())
        #expect(!rights.edits && !rights.changesRole && !rights.blocks)
        #expect(rights.deletes)
    }

    @Test func readOnlyModeOffersNothing() async throws {
        let scene = try await PeerScene()
        try scene.model.setReadOnly(true, for: scene.home)
        for text in [userText(), userText(isPending: true)] {
            let rights = UserRights(try user(text), me: try user(meText), session: try scene.session)
            #expect(!rights.edits && !rights.changesRole && !rights.blocks && !rights.decides && !rights.rejects && !rights.deletes && !rights.invites)
        }
    }

    @Test func tokensAreTheOwnOnesOrThoseOfServiceUsers() async throws {
        let (me, admin, auditor) = (try user(meText), try user(userText("user-one", role: "admin", isCurrent: true)), try user(userText("user-one", role: "auditor", isCurrent: true)))
        let (kim, runner) = (try user(), try user(userText("s", isService: true)))
        let session = try await session()
        #expect(UserRights(me, me: me, session: session).readsTokens)
        #expect(UserRights(auditor, me: auditor, session: session).readsTokens)
        #expect(!UserRights(kim, me: me, session: session).readsTokens)
        #expect(UserRights(runner, me: admin, session: session).readsTokens)
        #expect(!UserRights(runner, me: auditor, session: session).readsTokens)
        #expect(!UserRights(me, me: me, session: try await self.session(tokens: "")).readsTokens)
    }

    @Test func rolesHaveTheNamesOfTheDashboard() {
        #expect(everyRole.map { text(UserRole.title($0)) } == ["Owner", "Admin", "Network Admin", "Auditor", "User"])
        // Shown as it is.
        #expect(text(UserRole.title("billing_admin")) == "billing_admin")
    }

    @Test func aLowerRoleIsAwayFromOwnerAndAdminOrToUser() {
        for (old, new, isLower) in [
            ("admin", "auditor", true), ("admin", "network_admin", true), ("auditor", "user", true), ("billing_admin", "user", true), ("owner", "admin", true),
            ("user", "auditor", false), ("network_admin", "auditor", false), ("auditor", "admin", false), ("admin", "owner", false), ("user", "user", false),
        ] {
            #expect(UserRole.isLower(new, than: old) == isLower, "\(old) to \(new)")
        }
    }
}
