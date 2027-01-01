import Foundation
import NetBirdKit
import Observation

/// The access tokens of one user, and the way to make and delete them. The page of the user keeps it, so what is left to say
/// about a token is still there when the list opens again.
@Observable final class TokensModel: Identifiable {
    /// Why a token was not deleted, or may not have been. It stays until the next try or the next list.
    struct Failure {
        let error: APIError
        /// Whether the token was in the list that was loaded afterwards. Nil if none came, or if it may be an entry that could
        /// not be read.
        var isListed: Bool?
    }

    /// A token that was asked for and did not arrive.
    private struct Lost {
        let name: String
        let idsBefore: Set<AccessToken.ID>
        let skippedBefore: Int
    }

    let userID: User.ID
    private(set) var failure: Failure?
    /// Why the server made no token.
    private(set) var problem: APIError?
    /// The same, if an earlier token turned up meanwhile and took the form away.
    private var problemOfLatest: APIError?
    private(set) var finding: LostFinding?
    /// Tokens on the server that are most likely the ones that did not arrive here.
    private(set) var lostIDs: Set<AccessToken.ID> = []
    /// The server stopped taking the login after one of the own tokens was deleted. Until a list loads again.
    private(set) var isShutOut = false
    /// The new token. Shown in place of the form.
    private(set) var secret: ShownSecret?
    var isFormOpen = false {
        didSet {
            guard oldValue, !isFormOpen else { return }
            if let secret, secret.isPending { secret.forgetUnlessBack() }
            guard !lost.isEmpty else { return }
            // The form is gone, and the list has to say it from now on.
            if finding == nil { finding = .notThere }
            noticeCount += 1
        }
    }
    var name = ""
    var days: Int? = TokensModel.defaultDays
    /// Counts what is new to say in the list, and in the form.
    private(set) var noticeCount = 0
    private(set) var attemptCount = 0
    private(set) var isRunning = false
    private(set) var isPreparing = false

    static let defaultDays = 90

    /// The attempts whose token has not turned up, the latest last. They stay for later lists: a slow server can still make
    /// the token after a list without it.
    private var lost: [Lost] = []
    /// The request is out, and no answer has come yet. A list can have the new token before, and it would look like a lost one.
    @ObservationIgnored private var nameOut: String?
    /// What did arrive is not lost, whatever its name.
    @ObservationIgnored private var arrivedIDs: Set<AccessToken.ID> = []
    /// Until the next list loads, a refused login most likely comes from the deletion.
    @ObservationIgnored private var mayHaveDeletedOwn = false
    @ObservationIgnored private let users: UserStore
    private let records: RecordStore<AccessToken>
    @ObservationIgnored private let repository: UserRepository
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges
    /// From the login this session was opened with. It asks the keychain nothing, so there is no second Face ID prompt.
    @ObservationIgnored private let ownTokenID: AccessToken.ID?

    /// The session itself is not kept. Read-only mode can change while the page is open, and then this one is old.
    init(userID: User.ID, users: UserStore, session: ServerSession) {
        self.userID = userID
        self.users = users
        let repository = users.repository
        self.repository = repository
        records = RecordStore(isAllowed: session.allows(.read, module: UserRights.tokens), reads: session.reads) { () async throws(APIError) in
            try await repository.tokens(of: userID)
        }
        reads = session.reads
        changes = session.changes
        ownTokenID = session.ownTokenID
    }

    // MARK: The list

    var user: User? { users.list?.items.first { $0.id == userID } }
    var isMe: Bool { users.me?.id == userID }
    var list: ModelList<AccessToken>? { records.list }
    var loadProblem: APIError? { records.problem }
    var isLoading: Bool { records.isLoading }

    /// The next one to expire comes first, those without a date last.
    var visible: [AccessToken]? {
        list?.items.sorted {
            let (one, other) = ($0.expiresAt ?? .distantFuture, $1.expiresAt ?? .distantFuture)
            return one == other ? $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) : one < other
        }
    }

    /// Those of `lostIDs` that are still there.
    var lostTokens: [AccessToken] { (visible ?? []).filter { lostIDs.contains($0.id) } }

    /// Somebody can have made one with the same name elsewhere, in the dashboard for example. The app cannot tell.
    func lostSentences(in session: ServerSession) -> [LocalizedStringResource] {
        let lost = lostTokens
        let advice = if lost.contains(where: { offersDeleting($0, session) }) {
            LocalizedStringResource("If it was not made elsewhere, delete it. After that you can create a new one.", comment: "Below 'The new token did not arrive'.")
        } else if isMe {
            LocalizedStringResource("If it was not made elsewhere, it should be deleted. Only you can do that, with read-only mode off and a role that allows it.", comment: "Below 'The new token did not arrive', if it is a token of the user of the app and they may not delete it now.")
        } else {
            LocalizedStringResource("If it was not made elsewhere, somebody who may delete access tokens should delete it.", comment: "Below 'The new token did not arrive', if it is a token of a service user and the user of the app may not delete it.")
        }
        return lost.map { Self.mayBeLost($0.displayName) } + [advice] + Self.latest(problemOfLatest?.reasonForInvites, withQuote: true)
    }

    static func mayBeLost(_ name: String) -> LocalizedStringResource {
        LocalizedStringResource("The access token “\(name.withBreakPoints)” is in the list now. It may be the new one that did not arrive. In that case nobody has seen it, and it cannot be shown any more.", comment: "Sentences below the title 'The new token did not arrive'. The placeholder is the name of an access token. 'It' is this access token.")
    }

    private static func latest(_ reason: (text: LocalizedStringResource, quote: String?)?, withQuote: Bool = false) -> [LocalizedStringResource] {
        guard let reason else { return [] }
        return [LostFinding.latestFailed, reason.text] + (withQuote ? reason.quote.map { [.finished($0)] } ?? [] : [])
    }

    /// Carnelian made it for itself, and this session signs in with it.
    func isInUse(_ token: AccessToken) -> Bool { token.id == ownTokenID }

    /// A list from after a failed deletion says more than its notice.
    func refresh() async {
        let before = noticeCount, lostBefore = lostIDs
        if await load(), before == noticeCount { failure = nil }
        if !lostIDs.isSubset(of: lostBefore) { noticeCount += 1 }
    }

    @discardableResult private func load() async -> Bool {
        let hasLoaded = await records.load()
        if hasLoaded {
            (mayHaveDeletedOwn, isShutOut) = (false, false)
            settle()
        } else if mayHaveDeletedOwn, !isShutOut, loadProblem == .unauthorized {
            // It was the token of this app, and the login goes nowhere by itself.
            isShutOut = true
            failure = nil
            noticeCount += 1
        }
        return hasLoaded
    }

    // MARK: What the user may do

    private func rights(_ session: ServerSession) -> UserRights? { user.map { UserRights($0, me: users.me, session: session) } }

    /// `session` is always the current one of the page, here and below.
    func offersNew(_ session: ServerSession) -> Bool { rights(session)?.createsTokens == true }

    func offersDeleting(_ token: AccessToken, _ session: ServerSession) -> Bool { !isInUse(token) && rights(session)?.deletesTokens == true }

    // MARK: A new token

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasRightDays: Bool { days.map(UserRepository.tokenDays.contains) ?? false }
    var canCreate: Bool { !isRunning && secret == nil && !trimmedName.isEmpty && hasRightDays }
    var hasChanges: Bool { !name.isEmpty || days != Self.defaultDays }

    /// Loads first, to tell afterwards which token is new. Without a list there is no form.
    func startNew(_ session: ServerSession) async {
        guard !isPreparing, !isRunning, !isFormOpen, offersNew(session) else { return }
        isPreparing = true
        defer { isPreparing = false }
        let lostBefore = lostIDs
        // The list can have the lost one now, and that is what to look at then.
        guard await load(), !reads.isOver, offersNew(session), lostIDs == lostBefore else { return noticeCount += 1 }
        // A token whose page iOS took away can be back by now, or be about to.
        guard !isFormOpen, secret?.isPending != true else { return }
        (name, days, problem, problemOfLatest, secret) = ("", Self.defaultDays, nil, nil, nil)
        if finding == .notThere { finding = nil }
        isFormOpen = true
    }

    /// Goes through to the end, also when the app locks meanwhile. A token that arrives then is dropped. Never sends a
    /// second time by itself.
    func create(_ session: ServerSession) async {
        guard canCreate, let days, offersNew(session) else { return }
        isRunning = true
        problem = nil
        defer { isRunning = false }
        let lostBefore = lostIDs
        if !lost.isEmpty {
            // The attempt before comes first, or there could be two.
            if await !load() { finding = .unknown }
            guard finding != .unknown, lostIDs == lostBefore else { return sayWhatIsLost(since: lostBefore) }
        }
        guard !reads.isOver, let list else { return }
        finding = nil
        let name = trimmedName, owner = isMe ? nil : user?.displayName
        await changes.run(.newToken, isShown: { [reads] in !reads.isOver }) { deadline in
            nameOut = name
            do throws(APIError) {
                let outcome = try await repository.limited(by: deadline).createToken(for: userID, name: name, days: days)
                nameOut = nil
                switch outcome {
                case .created(let (token, text)):
                    let shown = ShownSecret(text, kind: .accessToken(user: owner, expiresAt: token.expiresAt))
                    // Empties it right away if the app is locked by now.
                    reads.watch(shown, as: UnseenSecret(id: token.id, name: token.displayName, kind: shown.kind, tokenOwner: userID))
                    secret = shown
                    arrivedIDs.insert(token.id)
                    records.add(token)
                    // A list that came meanwhile can have one from before, too.
                    let known = lostIDs
                    settle()
                    if lostIDs != known { noticeCount += 1 }
                    return true
                case .outcomeUnknown:
                    lost.append(Lost(name: name, idsBefore: Set(list.items.map(\.id)), skippedBefore: list.skipped))
                    finding = .unknown
                    await loadAfterAnswer()
                }
            } catch {
                nameOut = nil
                problem = error
                // The clear no is only about this one. One before can be there by now.
                if !lost.isEmpty { await loadAfterAnswer() }
            }
            return false
        }
        if secret == nil { sayWhatIsLost(since: lostBefore) }
    }

    /// A list that came while the request was out was not settled then. If no later one comes, what it has still counts. What it
    /// does not have can be there by now.
    private func loadAfterAnswer() async {
        guard await !load() else { return }
        settle()
        if !lost.isEmpty { finding = .unknown }
    }

    /// The list has the lost token: the form has nothing left to do. Otherwise it stays open and says what is known.
    private func sayWhatIsLost(since before: Set<AccessToken.ID>) {
        if lostIDs != before {
            problemOfLatest = problem
            isFormOpen = false
            noticeCount += 1
        } else {
            attemptCount += 1
        }
    }

    static let mayExist = LocalizedStringResource("The token may have been created", comment: "Title of a notice. The server did not confirm a new access token.")

    /// Above the list, below `mayExist`. Nil if everything turned up.
    var findingText: LocalizedStringResource? {
        finding == .unknown
            ? LocalizedStringResource("It did not arrive here, and Carnelian could not find out whether the server made one. Load this list again. If there is a new token in it that was not made elsewhere, nobody has seen it, and it should be deleted.", comment: "Notice above the list of access tokens, below 'The token may have been created'. The first 'it' is the access token.")
            : NewSetupKeySheet.text(finding)
    }

    /// What the form says after an attempt that left it open.
    var formNotice: (title: LocalizedStringResource, sentences: [LocalizedStringResource], quote: String?)? {
        let reason = problem?.reasonForInvites
        let latest = Self.latest(reason)
        return switch finding {
        case .unknown?:
            (Self.mayExist, [LocalizedStringResource("It did not arrive here, and Carnelian could not find out whether the server made one. If you save again, Carnelian looks at the list first.", comment: "Notice in the form for a new access token, below 'The token may have been created'. 'It' is the access token.")] + latest, reason?.quote)
        case .notThere?:
            (LocalizedStringResource("The token is not in the list so far", comment: "Title of a notice in the form for a new access token."), [LocalizedStringResource("It did not arrive here. A slow server can still create it, so Carnelian looks at the list first if you save again.", comment: "Sentences below 'The token is not in the list so far'. 'It' is the access token.")] + latest, reason?.quote)
        case nil:
            reason.map { (LocalizedStringResource("The token was not created", comment: "Error title above the form for a new access token. The reason follows."), [$0.text], $0.quote) }
        }
    }

    /// After every list that arrives.
    private func settle() {
        if let list, list.skipped == 0 {
            let ids = Set(list.items.map(\.id))
            for entry in unseen where !ids.contains(entry.id) { reads.forgetUnseen(entry.id) }
        }
        guard let list, !lost.isEmpty else { return }
        var open: [Lost] = []
        for (index, attempt) in lost.enumerated() {
            guard attempt.name != nameOut else {
                open.append(attempt)
                continue
            }
            // A name can come twice, so one from before does not count.
            let known = attempt.idsBefore.union(lostIDs).union(arrivedIDs)
            let new = list.items.filter { $0.name == attempt.name && !known.contains($0.id) }.map(\.id)
            guard !new.isEmpty else {
                open.append(attempt)
                continue
            }
            // With another attempt of the same name, one is enough for this one.
            let isLastOfName = !lost.dropFirst(index + 1).contains { $0.name == attempt.name }
            lostIDs.formUnion(isLastOfName ? new[...] : new.prefix(1))
        }
        lost = open
        // The answer brings the next look at those.
        guard !open.contains(where: { $0.name == nameOut }) else { return }
        // An entry that cannot be read may be one of them, also if it is new since the last list.
        finding = open.isEmpty ? nil : open.contains { list.skipped > $0.skippedBefore } ? .unknown : .notThere
    }

    /// The sheet with the new token, or the list below it, is off the screen. True if it has to come back.
    func comesBack() -> Bool {
        guard secret?.comesBack() == true else { return false }
        isFormOpen = true
        return true
    }

    /// Tokens whose page went before anybody had them.
    var unseen: [UnseenSecret] { reads.unseen.filter { $0.tokenOwner == userID } }
    var unseenCount: Int { reads.unseenCount }

    /// Once its page is off the screen.
    func forgetSecret() { secret = nil }

    // MARK: Deleting

    func warning(for token: AccessToken, _ session: ServerSession) -> ChangeWarning? {
        guard !isRunning, offersDeleting(token, session) else { return nil }
        let mayBeInUse = isMe && ownTokenID == nil
        let used = (list?.items ?? []).compactMap { token in token.lastUsed.map { (token, $0) } }
        return TokenQuestions.delete(token, mayBeInUse: mayBeInUse, lastUsed: used.max { $0.1 < $1.1 }?.0) { [self] in
            await delete(token)
        }
    }

    private func delete(_ token: AccessToken) async {
        guard !isRunning, !isInUse(token) else { return }
        isRunning = true
        failure = nil
        defer { isRunning = false }
        await changes.run(.tokenDeletion, isShown: { [reads] in !reads.isOver }) { deadline in
            do throws(APIError) {
                try await repository.limited(by: deadline).deleteToken(token.id, of: userID)
                records.forget(token.id)
                reads.forgetUnseen(token.id)
                lostIDs.remove(token.id)
                mayHaveDeletedOwn = isMe && ownTokenID == nil
                return true
            } catch {
                let new = Failure(error: error)
                failure = new
                mayHaveDeletedOwn = isMe && ownTokenID == nil && new.isUnclear
                return false
            }
        }
        if await load() { failure?.isListed = list?.has(token.id) }
        if failure != nil { noticeCount += 1 }
    }
}

extension AccessToken {
    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? id }

    func isExpired(now: Date = .now) -> Bool { expiresAt.map { $0 <= now } ?? false }

    /// The server leaves the time out until the first use.
    var isUnused: Bool {
        guard let used = raw["last_used"], used != .null else { return true }
        return used.text?.hasPrefix("0001-01-01") == true
    }
}

extension TokensModel.Failure {
    /// The server can fail after it did its work.
    var isUnclear: Bool {
        if case .serverFailure = error { return true }
        return error == .outcomeUnknown
    }

    var title: LocalizedStringResource {
        guard isUnclear || error == .notFound else { return LocalizedStringResource("The token was not deleted", comment: "Error title. The server did not delete an access token. The reason follows.") }
        return isListed == false
            ? LocalizedStringResource("The token is gone", comment: "Title of a notice. The server did not confirm that it deleted an access token, or did not find it.")
            : LocalizedStringResource("The token may not have been deleted", comment: "Title of a notice. The server did not confirm that it deleted an access token.")
    }

    var text: LocalizedStringResource {
        guard isUnclear || error == .notFound else { return error.reasonForInvites.text }
        return switch isListed {
        case false?: LocalizedStringResource("It is not in the list any more.", comment: "Sentence below 'The token is gone'. 'It' is the access token.")
        case true?: LocalizedStringResource("The server did not confirm it, and the token is still in the list. Try again.", comment: "Sentences below 'The token may not have been deleted'. Deleting was tried. 'It' is what was tried, not the thing itself.")
        case nil: LocalizedStringResource("Carnelian could not check the whole list, so the token may still be there.", comment: "Below 'The token may not have been deleted'.")
        }
    }

    var quote: String? { isUnclear ? nil : error.reasonForInvites.quote }
}

/// The question before a token is deleted.
enum TokenQuestions {
    static let deleteTitle = LocalizedStringResource("Delete token", comment: "Button that deletes an access token.")

    /// `mayBeInUse`: the app signs in with a pasted token and does not know which of the user's tokens it is.
    static func delete(_ token: AccessToken, mayBeInUse: Bool, lastUsed: AccessToken?, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Delete the token “\(token.displayName.withBreakPoints)”?", comment: "Title of a question. The placeholder is the name of an access token."),
            consequence: LocalizedStringResource("Everything that uses this access token stops working at once.", comment: "Text of the question before an access token is deleted. A program or a device can use the token."),
            selfLockout: mayBeInUse ? lockout(token, lastUsed) : nil,
            actionTitle: deleteTitle, perform: perform
        )
    }

    private static func lockout(_ token: AccessToken, _ lastUsed: AccessToken?) -> LocalizedStringResource {
        var paragraphs = [LocalizedStringResource("Carnelian signs in with a token you pasted and does not know which one of these it is. If it is this one, you have to sign in again afterwards.", comment: "Warning in the question before an access token is deleted.")]
        if let lastUsed {
            paragraphs.append(lastUsed.id == token.id
                ? LocalizedStringResource("It probably is this one. In this list, it was used last.", comment: "Warning in the question before an access token is deleted, after 'If it is this one, you have to sign in again afterwards.'")
                : LocalizedStringResource("The one used last in this list is “\(lastUsed.displayName.withBreakPoints)”.", comment: "Warning in the question before an access token is deleted. The placeholder is the name of another token, most likely the one the app uses."))
        }
        return LocalizedStringResource(paragraphs: paragraphs)
    }
}
