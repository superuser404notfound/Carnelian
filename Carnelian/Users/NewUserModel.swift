import Foundation
import NetBirdKit
import Observation

/// The invites of one session. Like the users, but nothing in here can bring a link back.
final class InviteStore {
    let repository: UserRepository
    private let records: RecordStore<UserInvite>

    init(session: ServerSession) {
        let repository = UserRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .users) { () async throws(APIError) in try await repository.invites() }
    }

    var list: ModelList<UserInvite>? { records.list }
    var problem: APIError? { records.problem }
    var completeVersion: Int { records.completeVersion }
    var isLoading: Bool { records.isLoading }

    @discardableResult func load() async -> Bool { await records.load() }
    func add(_ invite: UserInvite) { records.add(invite) }
    func forget(_ id: UserInvite.ID) { records.forget(id) }
}

/// The field with the address of the dashboard, where invite links lead to.
@Observable final class DashboardInput {
    var text: String
    /// The device did not keep the address, so nothing was sent.
    private(set) var isNotStored = false
    @ObservationIgnored private let dashboard: Dashboard

    init(_ dashboard: Dashboard) {
        self.dashboard = dashboard
        // Empty if the device does not say. A guess could send a token to somebody else.
        text = dashboard.address?.origin ?? ""
    }

    var address: ServerAddress? { try? ServerAddress(parsing: text) }
    var problem: AddressError? {
        do throws(AddressError) {
            _ = try ServerAddress(parsing: text)
            return nil
        } catch {
            return error
        }
    }

    /// The beginning, if somebody copied the address of a page from the browser.
    private var enough: ServerAddress? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = typed.range(of: "://")?.upperBound ?? typed.startIndex
        return typed[start...].firstIndex { "/?#".contains($0) }.flatMap { try? ServerAddress(parsing: String(typed[..<$0])) }
    }

    /// What is wrong with it, for below the field.
    var hint: LocalizedStringResource? {
        switch problem {
        case .empty?: LocalizedStringResource("Enter the address of the NetBird dashboard.", comment: "Below the empty field for the address of the dashboard.")
        case .notHTTPS?: LocalizedStringResource("Only an address with https is possible. The link has a secret in it.", comment: "Below the field for the address of the dashboard, if it starts with http://.")
        case .invalid?:
            enough.map { LocalizedStringResource("Only the part up to the host and port is wanted, so \($0.origin.withBreakPoints) is enough.", comment: "Below the field for the address of the dashboard, if somebody typed the address of one of its pages. The placeholder is the beginning of what they typed.") }
                ?? LocalizedStringResource("This is not an address.", comment: "Below the field for the address of the dashboard.")
        case nil: nil
        }
    }

    /// Before every attempt. "Nothing was sent" is only true for the one it came from.
    func forgetProblem() { isNotStored = false }

    /// Keeps it for the next time. Nil if there is nothing to go on with.
    func store() -> ServerAddress? {
        guard let address else { return nil }
        do {
            if dashboard.address != address { try dashboard.set(address) }
            isNotStored = false
            text = address.origin
            return address
        } catch {
            isNotStored = true
            return nil
        }
    }
}

/// One showing of the form for a new user. Never sends a second time by itself.
@Observable final class NewUserModel: Identifiable {
    enum Way: Hashable {
        /// The built-in login: somebody chooses a password behind the link, or gets one from the server.
        case link, password
        /// Another login service. Whether it sends a mail only the service knows.
        case invitation
    }

    /// What is on the server after an attempt that left the form open.
    enum Saved {
        case nothing
        /// Only the list can settle it.
        case unknown
        /// The server did not confirm it, and its list does not have it.
        case notThere
        /// The same, but a user or an invite from before has the email address.
        case taken
    }

    /// What there is to show instead of the form.
    enum Ending {
        case secret(ShownSecret, User.ID?)
        /// Nothing to show, only a page to open.
        case created(User)
        /// The server did not confirm it, but there is one now. Its link is lost.
        case inviteWithoutLink(email: String)
        /// The server confirmed them, but sent no password.
        case userWithoutPassword(User)
        /// The server did not confirm it, but there is one now.
        case found(User, mayHavePassword: Bool)
    }

    let isServiceUser: Bool
    var name = ""
    var email = ""
    var role = "user"
    var days = InviteLink.defaultDays
    var autoGroupIDs: Set<NetBirdGroup.ID> = []
    /// Nil if nobody can be made.
    var way: Way?
    let dashboard: DashboardInput

    private(set) var isSaving = false
    private(set) var saved = Saved.nothing
    private(set) var problem: APIError?
    private(set) var ending: Ending?
    /// Nothing was sent, because one of the chosen groups is gone or could not be checked.
    private var groupsWereRefused = false
    private(set) var attemptCount = 0
    /// For the choice, by name and without All. Nil if they could not be read.
    private(set) var groups: [NetBirdGroup]?

    @ObservationIgnored let ways: [Way]
    @ObservationIgnored let roles: [String]
    /// Nil if the account could not be read.
    @ObservationIgnored let hasBuiltInLogin: Bool?
    private struct Attempt {
        let way: Way?
        let name, email: String
        var idsBefore: Set<String> = []
    }

    /// The latest one, whatever came of it.
    private var sent: Attempt?
    /// Those that the server did not confirm, the latest last. They stay: a slow server can still make one after a list without it.
    private var lost: [Attempt] = []
    /// The one of them that `saved` is about.
    private var unsettled: Attempt?
    @ObservationIgnored private let users: UserStore
    @ObservationIgnored private let invites: InviteStore
    @ObservationIgnored private let groupStore: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    init(isServiceUser: Bool, account: Account?, hasGroups: Bool, users: UserStore, invites: InviteStore, groups: GroupStore, session: ServerSession) {
        self.isServiceUser = isServiceUser
        self.users = users
        self.invites = invites
        groupStore = groups
        self.groups = hasGroups ? Self.choice(groups.list) : nil
        reads = session.reads
        changes = session.changes
        dashboard = DashboardInput(session.dashboard)
        hasBuiltInLogin = account?.hasBuiltInLogin
        ways = isServiceUser ? [] : Self.ways(for: account)
        way = ways.first
        roles = UserRole.offered(for: nil, isServiceUser: isServiceUser, me: nil)
    }

    /// The first one is the suggestion. If the account cannot be read, the server decides.
    static func ways(for account: Account?) -> [Way] {
        switch account?.hasBuiltInLogin {
        case false?: [.invitation]
        case true? where account?.isLocalLoginDisabled == true: []
        case true?, nil: [.link, .password]
        }
    }

    private static func choice(_ groups: ModelList<NetBirdGroup>?) -> [NetBirdGroup]? {
        groups?.items.filter { !$0.isAll && $0.name != nil }.sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
    }

    // MARK: The form

    /// The built-in login is there, but the owner of the network has switched off making users for it.
    var isSwitchedOff: Bool { !isServiceUser && ways.isEmpty }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isNameMissing: Bool { trimmedName.isEmpty }
    /// Only what can never be one. The server takes anything.
    var isEmailWrong: Bool {
        guard !isServiceUser else { return false }
        let parts = trimmedEmail.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count != 2 || parts.contains(where: \.isEmpty) || trimmedEmail.contains(where: \.isWhitespace)
    }

    var hasChanges: Bool { !name.isEmpty || !email.isEmpty || !autoGroupIDs.isEmpty }

    var canSave: Bool {
        guard !isSaving, ending == nil, !isSwitchedOff, !isNameMissing, !isEmailWrong, roles.contains(role) else { return false }
        return way != .link || UserRepository.inviteDays.contains(days) && dashboard.address != nil
    }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile. A secret that arrives then is dropped.
    func save() async {
        guard canSave else { return }
        dashboard.forgetProblem()
        var link: ServerAddress?
        if way == .link {
            link = dashboard.store()
            guard link != nil else { return attemptCount += 1 }
        }
        isSaving = true
        problem = nil
        await changes.run(isShown: { [reads] in !reads.isOver }) { deadline in
            await send(with: users.repository.limited(by: deadline), dashboard: link)
            return switch ending {
            case .secret?: ConfirmedChanges.Note(change: .secret, isDone: true)
            case .created?: ConfirmedChanges.Note(change: .newUser, isDone: true)
            default: ConfirmedChanges.Note(change: [.link, .password].contains(sent?.way) ? .secret : .newUser, isDone: false)
            }
        }
        isSaving = false
        switch ending {
        // Not before: whoever locks the app while the list loads has seen the secret, and needs no note about it.
        case .secret?, .created?: await loadList()
        case .inviteWithoutLink?, .userWithoutPassword?, .found?: break
        case nil: attemptCount += 1
        }
    }

    @discardableResult private func loadList() async -> Bool { sent?.way == .link ? await invites.load() : await users.load() }

    private func send(with repository: UserRepository, dashboard: ServerAddress?) async {
        // Another one is only made if those before came to nothing so far.
        if !lost.isEmpty {
            await look()
            guard ending == nil, saved != .unknown else { return }
        }
        let (name, email) = (trimmedName, trimmedEmail)
        sent = Attempt(way: way, name: name, email: email)
        do throws(APIError) {
            // Somebody else can have made one while the form was open.
            sent?.idsBefore = Set(way == .link ? try await repository.invites().items.map(\.id) : try await repository.users().items.map(\.id))
        } catch {
            // Nothing was sent, and that is not because of the groups.
            (problem, groupsWereRefused) = (error, false)
            return
        }
        do throws(APIError) {
            if isServiceUser {
                guard case .created(let user) = try await repository.createServiceUser(name: name, role: role) else { return await lookAfterLoss() }
                users.add(user)
                ending = .created(user)
            } else if way == .link, let dashboard {
                guard case .created(let (invite, token)) = try await repository.createInvite(name: name, email: email, role: role, autoGroupIDs: autoGroupIDs.sorted(), days: days)
                else { return await lookAfterLoss() }
                invites.add(invite)
                show(Secret(InviteLink.url(token: token, dashboard: dashboard).absoluteString), .inviteLink(email: email, expiresAt: invite.expiresAt), of: invite.id)
            } else {
                guard case .created(let (user, password)) = try await repository.createUser(name: name, email: email, role: role, autoGroupIDs: autoGroupIDs.sorted())
                else { return await lookAfterLoss() }
                users.add(user)
                if let password { show(password, .password(email: email), of: user.id, isUser: true) } else {
                    // Another login service shows none, and there is nothing wrong with that.
                    ending = hasBuiltInLogin == true ? .userWithoutPassword(user) : .created(user)
                }
            }
        } catch {
            problem = error
            groupsWereRefused = error == .unexpectedResponse && !autoGroupIDs.isEmpty
            if groupsWereRefused { await loadGroups() }
        }
    }

    private func show(_ secret: Secret, _ kind: ShownSecret.Kind, of id: String, isUser: Bool = false) {
        let shown = ShownSecret(secret, kind: kind)
        // Empties it right away if the app is locked by now.
        reads.watch(shown, as: UnseenSecret(id: id, name: sent?.email ?? trimmedEmail, kind: kind))
        ending = .secret(shown, isUser ? id : nil)
    }

    /// A chosen group is gone, or is called All by now.
    private func loadGroups() async {
        groups = await groupStore.load() ? Self.choice(groupStore.list) : nil
        autoGroupIDs.formIntersection((groups ?? []).map(\.id))
    }

    // MARK: After a lost answer

    private func lookAfterLoss() async {
        guard let sent else { return }
        lost.append(sent)
        // The form can go while this looks.
        (saved, unsettled) = (.unknown, sent)
        await look()
    }

    /// Whether one of those that were lost is on the server. Settles `saved`, or ends the form.
    private func look() async {
        for isInvite in [true, false] {
            guard let last = lost.last(where: { ($0.way == .link) == isInvite }) else { continue }
            guard await isInvite ? invites.load() : users.load() else { return (saved, unsettled) = (.unknown, last) }
        }
        var findings: [(saved: Saved, attempt: Attempt)] = []
        for attempt in lost.reversed() {
            guard let saved = attempt.way == .link ? lookForInvite(attempt) : lookForUser(attempt) else { return }
            findings.append((saved, attempt))
        }
        guard let worst = findings.first(where: { $0.saved == .unknown }) ?? findings.first else { return }
        (saved, unsettled) = worst
    }

    /// Nil if it is there. Then the form has its ending. The same for `lookForUser`.
    private func lookForInvite(_ attempt: Attempt) -> Saved? {
        guard let list = invites.list else { return .unknown }
        let found = list.items.filter { $0.email?.lowercased() == attempt.email.lowercased() }
        if found.contains(where: { !attempt.idsBefore.contains($0.id) }) {
            ending = .inviteWithoutLink(email: attempt.email)
            return nil
        }
        return !found.isEmpty ? .taken : list.skipped == 0 ? .notThere : .unknown
    }

    private func lookForUser(_ attempt: Attempt) -> Saved? {
        guard let list = users.list else { return .unknown }
        let isSame = { (user: User) in user.email?.lowercased() == attempt.email.lowercased() }
        // Names can come twice, so somebody from before does not count.
        let found = list.items.first { user in
            !attempt.idsBefore.contains(user.id) && (isServiceUser ? user.isServiceUser == true && user.name == attempt.name : isSame(user))
        }
        if let found {
            ending = .found(found, mayHavePassword: attempt.way == .password)
            return nil
        }
        guard list.skipped == 0 else { return .unknown }
        return !isServiceUser && list.items.contains(where: isSame) ? .taken : .notThere
    }

    /// Nil if the list has them no more.
    func user(_ id: User.ID) -> User? { users.list?.items.first { $0.id == id } }

    // MARK: What is left to say

    /// The page in place of the form, if there is no secret to show. Its advice depends on what the user may do in the current session.
    func outcome(in session: ServerSession) -> (title: LocalizedStringResource, text: LocalizedStringResource)? {
        switch ending {
        case .inviteWithoutLink(let email)?: (
            LocalizedStringResource("The link did not arrive", comment: "Title of a page. An invite was made, but its link is lost."),
            LocalizedStringResource(paragraphs: [
                LocalizedStringResource("The server did not confirm the invite. One for \(email.withBreakPoints) is in the list now and may be the one, if nobody else made it meanwhile. Carnelian did not get its link and cannot fetch it later.", comment: "On the page after a new invite whose link is lost. The placeholder is an email address. The text goes on with who can get a new link."),
                Self.newLink(in: session),
            ])
        )
        case .userWithoutPassword(let user)?: (
            LocalizedStringResource("The password did not arrive", comment: "Title of a page. A user was made, but their password is lost."),
            session.deletesUsers
                ? LocalizedStringResource("\(user.displayName.withBreakPoints) is on the server now, but Carnelian did not get the password and cannot fetch it later. Delete the user and create them again.", comment: "On the page after a new user whose password is lost. The placeholder is the name of the user.")
                : LocalizedStringResource("\(user.displayName.withBreakPoints) is on the server now, but Carnelian did not get the password and cannot fetch it later. Somebody who may delete users has to delete them. After that you can create them again.", comment: "On the page after a new user whose password is lost, if the user of the app may not delete users. The placeholder is the name of the new user.")
        )
        case .found(let user, true)?: (
            Self.maybeCreated,
            LocalizedStringResource(paragraphs: [
                Self.mayBeTheOne(user),
                // No advice to delete them. It could be somebody a colleague has just made.
                LocalizedStringResource("If the server made up a password, Carnelian did not get it and cannot fetch it later. Ask whoever else manages this network before you do anything with this user.", comment: "On the page after a new user that the server did not confirm, after 'may be the one, if nobody else created them meanwhile'."),
            ])
        )
        case .found(let user, false)?: (
            Self.maybeCreated,
            Self.mayBeTheOne(user)
        )
        case .secret?, .created?, nil: nil
        }
    }

    private static func mayBeTheOne(_ user: User) -> LocalizedStringResource {
        LocalizedStringResource("The server did not confirm the new user. \(user.displayName.withBreakPoints) is in the list now and may be the one, if nobody else created them meanwhile.", comment: "On the page after a new user that the server did not confirm. The placeholder is the name of the user.")
    }

    private static func newLink(in session: ServerSession) -> LocalizedStringResource {
        switch (session.renewsInvites, session.deletesUsers) {
        case (true, true): LocalizedStringResource("If nobody else made it, renew it to get a new link, or delete it.", comment: "On the page after a new invite whose link is lost.")
        case (true, false): LocalizedStringResource("If nobody else made it, renew it to get a new link.", comment: "On the page after a new invite whose link is lost, if the user of the app may not delete invites.")
        case (false, _): LocalizedStringResource("If nobody else made it, somebody who may change users has to renew it to get a new link.", comment: "On the page after a new invite whose link is lost, if the user of the app may not renew invites.")
        }
    }

    var hasNotice: Bool { problem != nil || saved != .nothing || isDashboardNotStored }
    private var isDashboardNotStored: Bool { way == .link && dashboard.isNotStored }

    /// Whether the notice is about an invite. The choice on screen can be another one by now.
    var concernsInvite: Bool { (saved != .nothing ? unsettled?.way : problem == nil ? way : sent?.way) == .link }

    var noticeTitle: LocalizedStringResource {
        switch (saved, concernsInvite ? Way.link : nil) {
        case (.unknown, .link?): Self.maybeInvited
        case (.unknown, _): Self.maybeCreated
        case (.notThere, .link?): LocalizedStringResource("The invite is not on the server", comment: "Title of a notice in the form for a new user. The server did not confirm the invite, and the list does not have it.")
        case (.taken, .link?): LocalizedStringResource("There is an invite for this address already", comment: "Title of a notice in the form for a new user. The server did not confirm the invite, and an older one in the list has the address.")
        case (.taken, _): LocalizedStringResource("Somebody has this email address already", comment: "Title of a notice in the form for a new user. The server did not confirm the user, and somebody else in the list has the address.")
        case (.notThere, _): LocalizedStringResource("The user is not on the server", comment: "Title of a notice in the form for a new user. The server did not confirm the user, and the list does not have them.")
        case (_, .link?): LocalizedStringResource("The invite was not created", comment: "Error title above the form for a new user. The reason follows.")
        case (_, _): LocalizedStringResource("The user was not created", comment: "Error title above the form for a new user. The reason follows.")
        }
    }

    var noticeSentences: [LocalizedStringResource] {
        if isDashboardNotStored { return [DashboardField.notStored] }
        let sentences: [LocalizedStringResource] = switch saved {
        case .nothing: []
        case .unknown: [LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. If you save again, Carnelian checks the list first.", comment: "Notice in the form for a new user, a new setup key or a new policy.")]
        case .taken where concernsInvite: [LocalizedStringResource("The server did not confirm a new invite. One for this address was in the list before you tried.", comment: "Notice in the form for a new user, below 'There is an invite for this address already'.")]
        case .taken: [LocalizedStringResource("The server did not confirm a new user. Somebody with this address was in the list before you tried.", comment: "Notice in the form for a new user, below 'Somebody has this email address already'.")]
        case .notThere: [LocalizedStringResource("The server did not confirm it, and it is not in the list. You can try again.", comment: "Notice in the form for a new user.")]
        }
        let reason: LocalizedStringResource? = switch problem {
        case .unexpectedResponse? where groupsWereRefused: LocalizedStringResource("Carnelian could not check the chosen groups, so it sent nothing. One of them may be gone. Look at the choice again.", comment: "Reason why a new user, an invite or a setup key was not created.")
        case let problem?: problem.reasonForInvites.text
        case nil: nil
        }
        guard let reason else { return sentences }
        return sentences + (saved == .nothing ? [] : [LostFinding.latestFailed]) + [reason]
    }

    var quote: String? { problem.flatMap { $0.reasonForInvites.quote } }

    static let maybeInvited = LocalizedStringResource("The invite may have been created", comment: "Title of a notice. The server did not confirm a new invite.")
    static let maybeCreated = LocalizedStringResource("The user may have been created", comment: "Title of a notice. The server did not confirm a new user.")
}

/// What opens from the list of users: the form and the invites.
@Observable final class UserSheets {
    enum Sheet: Identifiable {
        case new(NewUserModel), invites(InvitesModel)

        var id: ObjectIdentifier {
            switch self {
            case .new(let model): ObjectIdentifier(model)
            case .invites(let model): ObjectIdentifier(model)
            }
        }

        var secret: ShownSecret? {
            switch self {
            case .new(let model): if case .secret(let secret, _)? = model.ending { secret } else { nil }
            case .invites(let model): model.secret
            }
        }
    }

    var sheet: Sheet? {
        didSet {
            if sheet == nil, let old = oldValue, let secret = old.secret, secret.isPending {
                returning = old
                secret.forgetUnlessBack()
            }
            // Closed before anybody knew, or a slow server can still make it. The next whole list of what was sent ends the notice.
            guard case .new(let form)? = oldValue, form.ending == nil, form.saved != .nothing else { return }
            notice = (form.concernsInvite, form.saved == .unknown, version(ofInvites: form.concernsInvite))
            noticeCount += 1
        }
    }
    var report: LocalizedStringResource? {
        guard let notice, notice.version == version(ofInvites: notice.isInvite) else { return nil }
        return notice.isInvite ? NewUserModel.maybeInvited : NewUserModel.maybeCreated
    }
    /// It went with a secret that nobody has yet.
    @ObservationIgnored private var returning: Sheet?

    /// Once the sheet is off the screen, whoever took it away.
    func sheetGone() {
        let gone = returning
        returning = nil
        if sheet == nil, let gone, gone.secret?.comesBack() == true { sheet = gone }
    }

    /// Links and passwords, as long as they are of use to somebody.
    func unseen(_ session: ServerSession) -> [UnseenSecret] {
        session.reads.unseen.filter { entry in
            switch entry.kind {
            case .inviteLink: invites.list?.has(entry.id) != false
            case .password: users.list?.has(entry.id) != false
            case .accessToken, .setupKey: false
            }
        }
    }

    private var notice: (isInvite: Bool, isUnknown: Bool, version: Int)?
    private func version(ofInvites isInvite: Bool) -> Int { isInvite ? invites.completeVersion : users.completeVersion }
    private(set) var noticeCount = 0
    private(set) var isPreparing = false
    /// Nil if it could not be read. `hasAskedForAccount` tells whether anybody tried.
    private(set) var account: Account?
    private(set) var hasAskedForAccount = false
    let invites: InviteStore

    /// Below `report`.
    var reportText: LocalizedStringResource {
        notice?.isUnknown == false
            ? LocalizedStringResource("The server did not confirm it, and the list has no new one so far. A slow server can still create it, so load the lists of users and invites again before you try once more.", comment: "Notice above the list of users, after the form for a new user was closed. 'It' is a user or an invite.")
            : LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. Load the lists of users and invites again before you try once more.", comment: "Notice above the list of users, after the form for a new user was closed.")
    }

    @ObservationIgnored private let users: UserStore
    @ObservationIgnored private let groups: GroupStore

    init(users: UserStore, groups: GroupStore, session: ServerSession) {
        self.users = users
        self.groups = groups
        invites = InviteStore(session: session)
    }

    /// Another login service has none. If the account cannot be read, the server decides.
    func offersInvites(_ session: ServerSession) -> Bool {
        hasAskedForAccount && account?.hasBuiltInLogin != false && session.allows(.read, .users)
    }

    /// `session` is always the current one of the page, here and below.
    func loadAccount(_ session: ServerSession) async {
        var new: Account?
        if session.user.permissions.allows(.read, "accounts") {
            let answer = await session.reads.run { [repository = users.repository] () async throws(APIError) in try await repository.account() }
            new = try? answer?.get()
        }
        guard !session.reads.isOver else { return }
        (account, hasAskedForAccount) = (new, true)
    }

    func startNew(isServiceUser: Bool, _ session: ServerSession) async {
        guard !isPreparing, sheet == nil, session.allows(.create, .users) else { return }
        isPreparing = true
        defer { isPreparing = false }
        // To tell afterwards who is new. With an old list, somebody else's user could pass for it.
        guard await users.load() else {
            if !session.reads.isOver { noticeCount += 1 }
            return
        }
        if !isServiceUser { await loadAccount(session) }
        let hasGroups = isServiceUser ? false : await groups.load()
        // A page with a secret that iOS took away can be back by now, or be about to.
        guard !session.reads.isOver, sheet == nil, returning == nil else { return }
        sheet = .new(NewUserModel(isServiceUser: isServiceUser, account: account, hasGroups: hasGroups, users: users, invites: invites, groups: groups, session: session))
    }

    func openInvites(_ session: ServerSession) {
        guard !isPreparing, returning == nil else { return }
        sheet = .invites(InvitesModel(invites: invites, groups: groups, isLocalLoginDisabled: account?.isLocalLoginDisabled == true, session: session))
    }
}
