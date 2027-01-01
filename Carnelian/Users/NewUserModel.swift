import Foundation
import NetBirdKit
import Observation

/// The invites of one session. Like the users, but nothing in here can bring a link back.
final class InviteStore {
    let repository: UserRepository
    let lost: LostUserForms
    private let records: RecordStore<UserInvite>

    init(session: ServerSession, lost: LostUserForms = LostUserForms()) {
        self.lost = lost
        let repository = UserRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .users) { () async throws(APIError) in try await repository.invites() }
    }

    var list: ModelList<UserInvite>? { records.list }
    var problem: APIError? { records.problem }
    var isLoading: Bool { records.isLoading }

    @discardableResult func load() async -> Bool {
        let hasLoaded = await records.load()
        if hasLoaded, let list { lost.settle(list) }
        return hasLoaded
    }
    /// The list right before something is sent.
    func fetch(with repository: UserRepository) async throws(APIError) -> ModelList<UserInvite> {
        let list = try await records.fetch { () async throws(APIError) in try await repository.invites() }
        lost.settle(list)
        return list
    }
    func add(_ invite: UserInvite) { records.add(invite) }
    func forget(_ id: UserInvite.ID) {
        records.forget(id)
        lost.forgetFound(id)
    }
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
            enough.map { LocalizedStringResource("Enter only the beginning of the address: \($0.origin.withBreakPoints)", comment: "Below the field for the address of the dashboard, if somebody typed the address of one of its pages. The placeholder is the beginning of what they typed, for example https://netbird.example.com.") }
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
        /// It turned up in a list that loaded behind the form.
        case found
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
    /// About the attempt that matters most, of those that the server did not confirm.
    var saved: Saved { lost.found.isEmpty ? lost.worst?.saved ?? .nothing : .found }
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
    /// The latest one, whatever came of it.
    private var sent: LostUsers.Attempt?
    /// Another one had turned up, so the latest was not sent.
    private var isHeldBack = false
    /// The one that `ending` is about, if it is not the latest.
    private var arrived: LostUsers.Attempt?
    @ObservationIgnored let lost = LostUsers()
    @ObservationIgnored private let users: UserStore
    @ObservationIgnored private let invites: InviteStore
    @ObservationIgnored private let groupStore: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    init(isServiceUser: Bool, account: Account?, hasGroups: Bool, users: UserStore, invites: InviteStore, groups: GroupStore, session: ServerSession) {
        self.isServiceUser = isServiceUser
        self.users = users
        self.invites = invites
        users.lost.add(lost)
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
        (problem, groupsWereRefused, isHeldBack) = (nil, false, false)
        var link: ServerAddress?
        if way == .link {
            link = dashboard.store()
            guard link != nil else { return attemptCount += 1 }
        }
        isSaving = true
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
        case .secret?, .created?, .userWithoutPassword?:
            if !lost.has(invites: sent?.way == .link) { await loadList() }
            await loadListsOfLost()
        case .inviteWithoutLink?, .found?: break
        case nil: attemptCount += 1
        }
    }

    @discardableResult private func loadList() async -> Bool { sent?.way == .link ? await invites.load() : await users.load() }

    private func send(with repository: UserRepository, dashboard: ServerAddress?) async {
        // The form can change while this waits, and the wrong way would make something nobody asked for.
        let attempt = entered
        guard attempt.way != .link || dashboard != nil else { return }
        // Another one is only made if those before came to nothing so far.
        if !lost.isEmpty {
            await look()
            guard mayGoOn() else { return }
        }
        sent = attempt
        do throws(APIError) {
            // Somebody else can have made one while the form was open, and one of those before can have arrived since the look.
            sent?.idsBefore = if attempt.way == .link {
                Set(try await invites.fetch(with: repository).items.map(\.id))
            } else {
                Set(try await users.fetch(with: repository).items.map(\.id))
            }
        } catch {
            // Nothing was sent.
            problem = error
            return
        }
        takeFound()
        guard mayGoOn() else { return }
        let (name, email) = (attempt.name, attempt.email)
        users.lost.isOut(attempt)
        do throws(APIError) {
            if isServiceUser {
                guard case .created(let user) = try await repository.createServiceUser(name: name, role: role) else { return await lookAfterLoss() }
                users.add(user)
                users.lost.know(user.id)
                ending = .created(user)
            } else if attempt.way == .link, let dashboard {
                guard case .created(let (invite, token)) = try await repository.createInvite(name: name, email: email, role: role, autoGroupIDs: autoGroupIDs.sorted(), days: days)
                else { return await lookAfterLoss() }
                invites.add(invite)
                users.lost.know(invite.id)
                show(Secret(InviteLink.url(token: token, dashboard: dashboard).absoluteString), .inviteLink(email: email, expiresAt: invite.expiresAt), of: invite.id)
            } else {
                guard case .created(let (user, password)) = try await repository.createUser(name: name, email: email, role: role, autoGroupIDs: autoGroupIDs.sorted())
                else { return await lookAfterLoss() }
                users.add(user)
                users.lost.know(user.id)
                if let password { show(password, .password(email: email), of: user.id, isUser: true) } else {
                    // Another login service shows none, and there is nothing wrong with that.
                    ending = hasBuiltInLogin == true ? .userWithoutPassword(user) : .created(user)
                }
            }
        } catch {
            problem = error
            groupsWereRefused = error == .unexpectedResponse && !autoGroupIDs.isEmpty
            let hasLeftAlone = users.lost.isAnswered()
            if groupsWereRefused { await loadGroups() }
            if hasLeftAlone { await loadList() }
            // The clear no is only about this one. One before can be there by now, and may be the reason.
            if !lost.isEmpty { await look() }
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
        users.lost.isAnswered()
        // Before the look: the form can go meanwhile.
        lost.add(sent)
        await look()
    }

    /// Whether one of those that were lost is on the server. Settles `saved`, or ends the form.
    private func look() async {
        await loadListsOfLost()
        takeFound()
    }

    /// The stores settle the lost ones with what comes.
    private func loadListsOfLost() async {
        if lost.has(invites: true), await !invites.load() { lost.listFailed(invites: true) }
        if lost.has(invites: false), await !users.load() { lost.listFailed(invites: false) }
    }

    private func takeFound() {
        guard ending == nil, let found = lost.takeFound() else { return }
        (ending, arrived) = (found.ending, found.attempt)
    }

    private func mayGoOn() -> Bool {
        isHeldBack = ending != nil
        return ending == nil && saved != .unknown
    }

    private var entered: LostUsers.Attempt { LostUsers.Attempt(way: way, name: trimmedName, email: isServiceUser ? "" : trimmedEmail) }

    /// Nil if the list has them no more.
    func user(_ id: User.ID) -> User? { users.list?.items.first { $0.id == id } }

    // MARK: What is left to say

    /// The page in place of the form, if there is no secret to show. Its advice depends on what the user may do in the current session.
    func outcome(in session: ServerSession) -> (title: LocalizedStringResource, text: LocalizedStringResource)? {
        guard let ending, let words = Self.words(for: ending, in: session) else { return nil }
        return latest.isEmpty ? words : (words.title, LocalizedStringResource(paragraphs: [words.text] + latest))
    }

    /// The page is about an attempt before, and this is what became of the latest one.
    private var latest: [LocalizedStringResource] {
        guard let arrived else { return [] }
        let (latest, isSame) = (entered, arrived.isFor(entered))
        if let reason {
            let title = isSame ? LostFinding.latestFailed : LocalizedStringResource("The latest attempt, for \(latest.label.withBreakPoints), did not work.", comment: "On the page about a new user or an invite from an earlier attempt. The placeholder is the email address or the name in the latest attempt. The reason follows.")
            return [title, reason] + (quote.map { [.finished($0)] } ?? [])
        }
        guard isHeldBack, !isSame else { return [] }
        return [LocalizedStringResource("This is about an earlier attempt. This time Carnelian looked at the list first and sent nothing for \(latest.label.withBreakPoints).", comment: "On the page about a new user or an invite from an earlier attempt. The placeholder is the email address or the name in the latest attempt.")]
    }

    static func words(for ending: Ending, in session: ServerSession) -> (title: LocalizedStringResource, text: LocalizedStringResource)? {
        switch ending {
        case .inviteWithoutLink(let email): (
            LocalizedStringResource("The link did not arrive", comment: "Title of a page. An invite was made, but its link is lost."),
            LocalizedStringResource(paragraphs: [
                mayBeTheOne(email),
                newLink(in: session),
            ])
        )
        case .userWithoutPassword(let user): (
            LocalizedStringResource("The password did not arrive", comment: "Title of a page. A user was made, but their password is lost."),
            session.deletesUsers
                ? LocalizedStringResource("\(user.displayName.withBreakPoints) is on the server now, but Carnelian did not get the password and cannot fetch it later. Delete the user, then create the user again.", comment: "On the page after a new user whose password is lost. The placeholder is the name of the user.")
                : LocalizedStringResource("\(user.displayName.withBreakPoints) is on the server now, but Carnelian did not get the password and cannot fetch it later. Somebody who may delete users has to delete this user. After that you can create the user again.", comment: "On the page after a new user whose password is lost, if the user of the app is not allowed to delete users. The placeholder is the name of the new user.")
        )
        case .found(let user, true): (
            maybeCreated,
            LocalizedStringResource(paragraphs: [
                mayBeTheOne(user),
                // No advice to delete them. It could be somebody a colleague has just made.
                LocalizedStringResource("If the server made up a password, Carnelian did not get it and cannot fetch it later. Ask whoever else manages this network before you do anything with this user.", comment: "On the page after a new user that the server did not confirm, after 'may be this new user, if nobody else created the user meanwhile'."),
            ])
        )
        case .found(let user, false): (
            maybeCreated,
            mayBeTheOne(user)
        )
        case .secret, .created: nil
        }
    }

    private static func mayBeTheOne(_ ending: Ending) -> LocalizedStringResource? {
        switch ending {
        case .inviteWithoutLink(let email): mayBeTheOne(email)
        case .found(let user, _): mayBeTheOne(user)
        case .secret, .created, .userWithoutPassword: nil
        }
    }

    private static func mayBeTheOne(_ email: String) -> LocalizedStringResource {
        LocalizedStringResource("The server did not confirm the invite. One for \(email.withBreakPoints) is in the list now and may be the one, if nobody else made it meanwhile. Carnelian did not get its link and cannot fetch it later.", comment: "On the page after a new invite whose link is lost, and in its form. The placeholder is an email address. On the page the text goes on with who can get a new link.")
    }

    private static func mayBeTheOne(_ user: User) -> LocalizedStringResource {
        LocalizedStringResource("The server did not confirm the new user. \(user.displayName.withBreakPoints) is in the list now and may be this new user, if nobody else created the user meanwhile.", comment: "On the page after a new user that the server did not confirm, and in its form. The placeholder is the name of the user in the list. The app does not know whether it is the one that was just created.")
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
    var concernsInvite: Bool { (saved != .nothing ? (lost.found.first?.attempt ?? lost.worst)?.way : problem == nil ? way : sent?.way) == .link }

    var noticeTitle: LocalizedStringResource {
        switch (saved, concernsInvite ? Way.link : nil) {
        case (.unknown, .link?), (.found, .link?): Self.maybeInvited
        case (.unknown, _), (.found, _): Self.maybeCreated
        case (.notThere, .link?): LocalizedStringResource("The invite is not in the list so far", comment: "Title of a notice in the form for a new user. The server did not confirm the invite, and the list does not have it.")
        case (.taken, .link?): LocalizedStringResource("There is an invite for this address already", comment: "Title of a notice in the form for a new user. The server did not confirm the invite, and an older one in the list has the address.")
        case (.taken, _): LocalizedStringResource("Somebody has this email address already", comment: "Title of a notice in the form for a new user. The server did not confirm the user, and somebody else in the list has the address.")
        case (.notThere, _): LocalizedStringResource("The user is not in the list so far", comment: "Title of a notice in the form for a new user. The server did not confirm the user, and the list does not have them.")
        case (_, .link?): LocalizedStringResource("The invite was not created", comment: "Error title above the form for a new user. The reason follows.")
        case (_, _): LocalizedStringResource("The user was not created", comment: "Error title above the form for a new user. The reason follows.")
        }
    }

    var noticeSentences: [LocalizedStringResource] {
        let sentences: [LocalizedStringResource] = switch saved {
        case .nothing: []
        case .found: lost.found.first.flatMap { Self.mayBeTheOne($0.ending) }.map { [$0] } ?? []
        case .unknown: [LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. If you save again, Carnelian checks the list first.", comment: "Notice in the form for a new user, a new setup key or a new policy. Creating it was tried. 'It' is what was tried, not the thing itself.")]
        case .taken where concernsInvite: [LocalizedStringResource("The server did not confirm a new invite. One for this address was in the list before you tried. A slow server can still create it, so Carnelian checks the list first if you save again.", comment: "Notice in the form for a new user, below 'There is an invite for this address already'.")]
        case .taken: [LocalizedStringResource("The server did not confirm a new user. Somebody with this address was in the list before you tried. A slow server can still create it, so Carnelian checks the list first if you save again.", comment: "Notice in the form for a new user, below 'Somebody has this email address already'.")]
        case .notThere: [LocalizedStringResource("The server did not confirm it. A slow server can still create it, so Carnelian checks the list first if you save again.", comment: "Notice in the form for a new user, a new setup key or a new policy that is not in the list so far. The first 'it' is that the entry was created, the second is the entry. 'The new entry' is fine.")]
        }
        guard let reason else { return sentences }
        return sentences + (saved == .nothing ? [] : [LostFinding.latestFailed]) + [reason]
    }

    /// Why the latest attempt did not work.
    private var reason: LocalizedStringResource? {
        if isDashboardNotStored { return DashboardField.notStored }
        if groupsWereRefused { return LocalizedStringResource("Carnelian could not check the chosen groups, so it sent nothing. One of them may be gone. Look at the choice again.", comment: "Reason why a new user, an invite or a setup key was not created.") }
        return problem?.reasonForInvites.text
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
            // Closed before anybody knew, or a slow server can still make it.
            guard case .new(let form)? = oldValue else { return }
            users.lost.formClosed(form.lost)
            if !form.lost.isEmpty { ownNoticeCount += 1 }
        }
    }
    func reports(in session: ServerSession) -> [LostUserForms.Report] { users.lost.reports(in: session, users: users.list, invites: invites.list) }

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

    private var ownNoticeCount = 0
    /// Counts what is new to say above the list.
    var noticeCount: Int { ownNoticeCount + users.lost.noticeCount }
    private(set) var isPreparing = false
    /// Nil if it could not be read. `hasAskedForAccount` tells whether anybody tried.
    private(set) var account: Account?
    private(set) var hasAskedForAccount = false
    var invites: InviteStore { users.invites }

    @ObservationIgnored private let users: UserStore
    @ObservationIgnored private let groups: GroupStore

    init(users: UserStore, groups: GroupStore) {
        self.users = users
        self.groups = groups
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
            if !session.reads.isOver { ownNoticeCount += 1 }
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
