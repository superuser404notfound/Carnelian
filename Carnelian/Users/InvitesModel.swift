import Foundation
import NetBirdKit
import Observation

/// The invites on screen, and the way to renew and delete them.
@Observable final class InvitesModel {
    enum Action {
        case renew, delete
    }

    /// Why something did not happen, or may not have. It stays until the next try.
    struct Failure {
        let action: Action
        let error: APIError
        /// Whether the invite was in the list that was loaded afterwards. Nil if none came, or if it may be an entry that could
        /// not be read.
        var isListed: Bool?
    }

    let invites: InviteStore
    let dashboard: DashboardInput
    /// Nobody can accept an invite then.
    let isLocalLoginDisabled: Bool
    /// The new link. Shown in place of the list.
    private(set) var secret: ShownSecret?
    private(set) var failure: Failure?
    private(set) var noticeCount = 0
    private(set) var isRunning = false

    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    init(invites: InviteStore, groups: GroupStore, isLocalLoginDisabled: Bool, session: ServerSession) {
        self.invites = invites
        self.groups = groups
        self.isLocalLoginDisabled = isLocalLoginDisabled
        reads = session.reads
        changes = session.changes
        dashboard = DashboardInput(session.dashboard)
    }

    /// The newest first, that is the one somebody has just made.
    var visible: [UserInvite]? {
        invites.list?.items.sorted { ($0.createdAt ?? .distantPast, $0.id) > ($1.createdAt ?? .distantPast, $1.id) }
    }

    /// `isExpired` is from when the list was loaded. Nil if the server says neither.
    static func isExpired(_ invite: UserInvite, now: Date = .now) -> Bool? {
        if invite.isExpired == true { return true }
        return invite.expiresAt.map { $0 <= now } ?? invite.isExpired
    }

    /// The groups the invite still has although they were deleted. Nil without a complete list of the groups.
    func missingGroupCount(of invite: UserInvite) -> Int? {
        guard let list = groups.list, groups.problem == nil, list.skipped == 0 else { return nil }
        return Set(invite.autoGroupIDs ?? []).subtracting(list.items.map(\.id)).count
    }

    func groupNames(of invite: UserInvite) -> [String] {
        let known = Set((groups.list?.items ?? []).map(\.id))
        return UserDetailModel.groupNames(Set(invite.autoGroupIDs ?? []).intersection(known), in: groups.list?.items ?? [])
    }

    /// Some groups of the invite are not in the list, and nobody knows whether they were deleted.
    func hasUnknownGroups(_ invite: UserInvite) -> Bool {
        // Not while the first list is on its way.
        guard missingGroupCount(of: invite) == nil, groups.list != nil || !groups.isLoading else { return false }
        return !Set(invite.autoGroupIDs ?? []).isSubset(of: (groups.list?.items ?? []).map(\.id))
    }

    func refresh() async {
        // At the same time, or the invites would say for a moment that their groups could not be read.
        async let areGroupsLoaded = groups.load()
        await invites.load()
        _ = await areGroupsLoaded
    }

    // MARK: Asking

    func offers(_ action: Action, _ session: ServerSession) -> Bool {
        switch action {
        case .renew: !isLocalLoginDisabled && session.renewsInvites
        case .delete: session.deletesUsers
        }
    }

    /// Nil if the link would lead nowhere, which the field below the list says.
    func warning(for action: Action, _ invite: UserInvite) -> ChangeWarning? {
        guard !isRunning else { return nil }
        switch action {
        case .renew:
            guard let address = dashboard.address else { return nil }
            return InviteQuestions.renew(invite, days: InviteLink.defaultDays, dashboard: address) { [self] in await renew(invite) }
        case .delete:
            return InviteQuestions.delete(invite) { [self] in await delete(invite) }
        }
    }

    func forgetSecret() { secret = nil }

    // MARK: Sending

    private func renew(_ invite: UserInvite) async {
        guard !isRunning else { return }
        failure = nil
        guard let address = dashboard.store() else { return noticeCount += 1 }
        isRunning = true
        defer { isRunning = false }
        await changes.run(.inviteRenewal, isShown: { [reads] in !reads.isOver }) { deadline in
            do throws(APIError) {
                switch try await invites.repository.limited(by: deadline).renewInvite(id: invite.id, days: InviteLink.defaultDays) {
                case .created(let (expiresAt, token)):
                    let email = invite.email ?? invite.displayName
                    let shown = ShownSecret(
                        Secret(InviteLink.url(token: token, dashboard: address).absoluteString), kind: .inviteLink(email: email, expiresAt: expiresAt)
                    )
                    // Empties it right away if the app is locked by now.
                    reads.watch(shown, as: UnseenSecret(id: invite.id, name: email, kind: shown.kind))
                    secret = shown
                    // It has a link again, so the notice about a lost one is over.
                    invites.lost.forgetFound(invite.id)
                    return true
                case .outcomeUnknown: failure = Failure(action: .renew, error: .outcomeUnknown)
                }
            } catch {
                failure = Failure(action: .renew, error: error)
            }
            return false
        }
        // The question goes on until this ends. With "Done" on the new link, the list would come back with it.
        if secret != nil { Task { await invites.load() } } else { await loadAfter(invite) }
    }

    private func delete(_ invite: UserInvite) async {
        guard !isRunning else { return }
        failure = nil
        dashboard.forgetProblem()
        isRunning = true
        defer { isRunning = false }
        await changes.run(.inviteDeletion, isShown: { [reads] in !reads.isOver }) { deadline in
            do throws(APIError) {
                try await invites.repository.limited(by: deadline).deleteInvite(id: invite.id)
                invites.forget(invite.id)
                return true
            } catch {
                failure = Failure(action: .delete, error: error)
                return false
            }
        }
        await loadAfter(invite)
    }

    private func loadAfter(_ invite: UserInvite) async {
        if await invites.load() { failure?.isListed = invites.list?.has(invite.id) }
        if failure != nil { noticeCount += 1 }
    }
}

extension UserInvite {
    var displayName: String {
        [name, email].compactMap(\.self).first { !$0.isEmpty } ?? id
    }
}

extension InvitesModel.Failure {
    private var isUnknown: Bool {
        // The server can fail after it did its work.
        if case .serverFailure = error { return true }
        return error == .outcomeUnknown
    }

    var title: LocalizedStringResource {
        switch action {
        case .renew where isUnknown: LocalizedStringResource("The invite may have been renewed", comment: "Title of a notice. The server did not confirm that it renewed an invite.")
        case .renew: LocalizedStringResource("The invite was not renewed", comment: "Error title. The reason follows.")
        case .delete where isUnknown || error == .notFound: isListed == false
            ? LocalizedStringResource("The invite is gone", comment: "Title of a notice. The server did not confirm that it deleted an invite, or did not find it.")
            : LocalizedStringResource("The invite may not have been deleted", comment: "Title of a notice. The server did not confirm that it deleted an invite.")
        case .delete: LocalizedStringResource("The invite was not deleted", comment: "Error title. The reason follows.")
        }
    }

    var sentences: [LocalizedStringResource] {
        if action == .renew, isUnknown {
            return isListed == false
                ? [LocalizedStringResource("The server did not confirm it, and the invite is not in the list any more.", comment: "Sentence below 'The invite may have been renewed'. Renewing was tried. 'It' is what was tried, not the thing itself.")]
                : [LocalizedStringResource("The server did not confirm it, and a new link did not arrive. The old link may not work any more. Renew the invite again to get a link that works.", comment: "Sentences below 'The invite may have been renewed'. Renewing was tried. The first 'it' is that, not the invite. 'May not' is a possibility, not a ban.")]
        }
        if isUnknown || error == .notFound {
            return switch isListed {
            case false?: [LocalizedStringResource("It is not in the list any more. Someone may have used it, or it was deleted.", comment: "Notice about an invite. 'It' is the invite.")]
            case true?: [LocalizedStringResource("The server did not confirm it, and the invite is still in the list. Try again.", comment: "Notice about an invite that should be deleted. 'It' is what was tried, not the thing itself.")]
            case nil: [LocalizedStringResource("Carnelian could not check the whole list, so the invite may still be there.", comment: "Notice about an invite.")]
            }
        }
        return [error.reasonForInvites.text]
    }

    var quote: String? { error.reasonForInvites.quote }
}

extension APIError {
    /// Like `UserFailure.reason(_:)`, but that one blames an unreadable answer on a change to an existing user.
    @MainActor var reasonForInvites: (text: LocalizedStringResource, quote: String?) {
        self == .unexpectedResponse ? (ErrorText(self).advice, nil) : UserFailure.reason(self)
    }
}

/// For the buttons and for advice alike, so nobody is told to do what they cannot.
extension ServerSession {
    var renewsInvites: Bool { allows(.update, .users) }
    var deletesUsers: Bool { allows(.delete, .users) }
}

/// The sentences of the questions before a change to an invite.
enum InviteQuestions {
    static let renewTitle = LocalizedStringResource("Renew", comment: "Button that makes a new link for an invite. The old link stops working.")
    static let deleteTitle = LocalizedStringResource("Delete invite", comment: "Button that deletes an invite. Its link stops working.")

    static func renew(_ invite: UserInvite, days: Int, dashboard: ServerAddress, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Renew the invite for \(invite.displayName.withBreakPoints)?", comment: "Title of a question. The placeholder is the name of a person."),
            consequence: LocalizedStringResource(paragraphs: [
                LocalizedStringResource("You get a new link. The old one stops working at once, even if you have sent it already.", comment: "In the question before an invite is renewed."),
                LocalizedStringResource("The new link works for \(days) days and leads to \(dashboard.origin.withBreakPoints).", comment: "In the question before an invite is renewed. The first placeholder is a number, the second the address of the NetBird dashboard."),
            ]),
            selfLockout: nil, actionTitle: renewTitle, perform: perform
        )
    }

    static func delete(_ invite: UserInvite, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Delete the invite for \(invite.displayName.withBreakPoints)?", comment: "Title of a question. The placeholder is the name of a person."),
            consequence: LocalizedStringResource("Its link stops working at once. To let this person in later, create a new invite.", comment: "Text of the question before an invite is deleted. 'Its' is the invite."),
            selfLockout: nil, actionTitle: deleteTitle, perform: perform
        )
    }
}
