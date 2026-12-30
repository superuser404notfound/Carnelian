import Foundation
import LocalAuthentication
import NetBirdKit
import Observation
import Security

/// What the way to a server needs from outside.
struct ConnectTools {
    /// The same store the app opens servers with.
    let credentials: any CredentialStoring
    var pins = CertificatePins()
    var transport: (ServerAddress, _ pin: String?) -> any HTTPTransport = { URLSessionTransport(address: $0, pinnedFingerprint: $1) }
    var certificate: (ServerAddress) async throws -> CertificateSummary = { try await presentedCertificate(at: $0) }
    var hasPasscode: () -> Bool = CredentialStore.isPasscodeSet
    var sheet: any LoginSheet = SystemLoginSheet()
    var ports = BrowserLogin.ports
    var loginTimeout = Duration.seconds(300)
    /// How long a browser login may wait in memory while the app is locked.
    var lockLimit = Duration.seconds(300)
    var expiry = TokenExpiry()
    var clearClipboard: () -> Void = { SecretClipboard.clear() }

    /// Whether iOS accepts the server's certificate by itself. Sends no login. Without an answer it does not.
    func isTrusted(_ address: ServerAddress) async -> Bool {
        (try? await OpenRequests(address: address, transport: transport(address, nil)).get("/api/instance")) != nil
    }
}

/// The way from an address to a saved login, for one presentation of the screens.
///
/// The order is fixed: the address, then the certificate, and only then anything with a login. The login is saved once
/// the server has accepted it.
@Observable final class ConnectModel: Identifiable, LockObserving {
    /// Why the user has to look at a certificate.
    enum CertificateReason: Equatable {
        /// This device never accepted one here.
        case firstVisit
        /// There is a login and no pin, so iOS trusted the one before by itself.
        case noLongerTrusted
        /// Another one than the user confirmed a moment ago. Nothing was saved.
        case justChanged(isTrusted: Bool)
    }

    enum Step: Equatable {
        case address
        case certificate(CertificateSummary, CertificateReason = .firstVisit)
        /// iOS refuses this certificate at this address, whatever the user confirms.
        case certificateHelp(wasTrusted: Bool = false)
        case certificateChanged(confirmed: String, shown: String)
        case method(browserAvailable: Bool)
        case browser
        case token
        case expiry([TokenSummary])
        case done
    }

    enum Problem: Equatable {
        case noPasscode
        case address(AddressError)
        case setupRequired
        case alreadyListed(ServerRecord)
        /// The keychain did not hand out or keep something.
        case storage
        /// What the device stored about the confirmed certificate is no fingerprint.
        case certificateDamaged
        case notAToken
        /// The server knows the token, but does not say whose it is. NetBird 0.86.0 does that for service users.
        case serviceUserToken
        case api(APIError)
        case browser(BrowserLoginError)
        case token(TokenIssueError)
        /// The login was accepted but not saved. The name is that of a new token that is still on the server.
        case notSaved(leftover: String?)
        /// The server the user came from is no longer in the list, or has another address. Nothing was saved.
        case serverGone(leftover: String?)
        /// The login is saved, the server is not in the list yet.
        case notListed
    }

    enum Reminder {
        case none, offered, scheduled, refused
    }

    /// Whether the token the user entered may still be in there. The app does not look.
    enum Clipboard {
        case untouched, mayHaveToken, cleared
    }

    private(set) var step = Step.address
    private(set) var problem: Problem?
    private(set) var isWorking = false
    /// A token is being created or saved. Stopping now could leave one behind that nobody knows of.
    private(set) var isCommitting = false
    private(set) var reminder = Reminder.none
    private(set) var expiresAt: Date?
    /// The token of the login before was made by the app and could not be deleted.
    private(set) var oldTokenMayRemain = false
    /// Who signs in here. Nil until the server has said it.
    private var userID: User.ID?
    /// Whose the token of the login before is. Nil if nobody knows.
    private var oldUserID: User.ID?
    private(set) var clipboard = Clipboard.untouched

    var addressText = ""
    /// Dropped when the step is left and when the app locks.
    var tokenText = ""
    var days: Int? = 90

    /// The server that gets a login, if the user came from there.
    let server: ServerRecord?
    /// The address that was checked last.
    private(set) var address: ServerAddress?
    /// The login is saved and only the entry in the list is missing.
    private(set) var isListingLeft = false
    /// The user confirmed the certificate by its fingerprint. The browser does not know that one, so it would warn, and
    /// whoever clicks the warning away could type the password for somebody else. Then only a token is offered.
    private(set) var isPinned = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let tools: ConnectTools
    /// Accepted by the server, waiting for the answer about its expiry.
    @ObservationIgnored private var accepted: StoredLogin?
    /// Confirmed in this presentation. Written together with the login, so nothing is left if the user stops before.
    /// It stays when the server shows another one, so that one is still a change after a step back.
    @ObservationIgnored private var confirmed: [ServerAddress: String] = [:]
    /// The server in the list this login is for. If it is gone in the end, it stays gone.
    @ObservationIgnored private var target: ServerRecord?
    @ObservationIgnored private var browserAvailable = false
    @ObservationIgnored private var hasLeft = false
    @ObservationIgnored private var lockedAt = ContinuousClock.now
    /// Goes up when the work is stopped. Whoever waited and finds another number is too late.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var work: Task<Void, Never>?

    init(app: AppModel, tools: ConnectTools, server: ServerRecord? = nil) {
        self.app = app
        self.tools = tools
        self.server = server
        addressText = server?.address.origin ?? ""
        app.observeLocks(self)
        checkPasscode()
    }

    /// Where a new token that is left behind can be deleted.
    var tokenPlace: TokenPlace {
        guard let address = address ?? server?.address else { return .browser(.you, isElsewhere: false) }
        // Confirmed on the way, and only stored together with the login. A session from before knows another certificate.
        if step != .done, confirmed[address] != nil { return .browser(.you, isElsewhere: true) }
        return TokenPlace(at: address, of: userID.map(TokenPlace.Owner.user) ?? .unknown, app: app, pins: tools.pins)
    }

    /// The same for the token of the login before, once the new one is saved.
    var oldTokenPlace: TokenPlace {
        guard let address = address ?? server?.address else { return .browser(.someone, isElsewhere: false) }
        let place = TokenPlace(at: address, of: oldUserID.map(TokenPlace.Owner.user) ?? .unknown, app: app, pins: tools.pins)
        // Known before the new session is open.
        if let oldUserID, oldUserID != userID, case .browser(_, let isElsewhere) = place { return .browser(.other, isElsewhere: isElsewhere) }
        return place
    }

    // MARK: Address and certificate

    /// For the return from the Settings app too.
    func checkPasscode() {
        if !tools.hasPasscode() {
            problem = .noPasscode
        } else if problem == .noPasscode {
            problem = nil
        }
    }

    func checkAddress() async {
        guard step == .address else { return }
        await run { [self] mine in
            guard tools.hasPasscode() else { return problem = .noPasscode }
            let address: ServerAddress
            do throws(AddressError) {
                address = try ServerAddress(parsing: addressText)
            } catch {
                return problem = .address(error)
            }
            do {
                try readList()
            } catch {
                return problem = .storage
            }
            let listed = listed(at: address)
            target = server ?? listed
            guard !isTargetGone(from: address) else { return problem = .serverGone(leftover: nil) }
            if server == nil, let listed {
                let hasLogin = await hasLogin(for: address)
                guard mine == attempt else { return }
                if hasLogin { return problem = .alreadyListed(listed) }
            }
            if self.address != address { isListingLeft = false }
            self.address = address
            await inspect(address, mine)
        }
    }

    /// Nothing in here carries a login.
    private func inspect(_ address: ServerAddress, _ mine: Int) async {
        let stored, pin: String?
        do {
            stored = try await countingPin(for: address)
            pin = stored ?? confirmed[address]
        } catch {
            guard mine == attempt else { return }
            // Taking this for "no pin yet" would offer a changed certificate as if it were the first one.
            return problem = problem(for: error)
        }
        guard mine == attempt else { return }
        isPinned = pin != nil

        var summary: CertificateSummary?
        do {
            // Before the first request, because it waits while iOS asks about the local network.
            summary = try await tools.certificate(address)
            guard mine == attempt else { return }
            let transport = tools.transport(address, pin)
            let isUnfinished = try await OpenRequests(address: address, transport: transport).isSetupRequired()
            guard mine == attempt else { return }
            if isUnfinished {
                step = .address
                return problem = .setupRequired
            }
            var isOffered = false
            if pin == nil { isOffered = try await browserLogin(transport).isOffered(at: address) }
            guard mine == attempt else { return }
            browserAvailable = isOffered
            step = .method(browserAvailable: isOffered)
        } catch {
            guard mine == attempt else { return }
            switch error as? APIError ?? .unreachable {
            case .certificateRejected where pin == nil && !(address.allowsFingerprintConfirmation && summary == nil):
                // A login without a pin was made while iOS trusted the server.
                let wasTrusted = await hasLogin(for: address)
                guard mine == attempt else { return }
                if address.allowsFingerprintConfirmation, let summary {
                    step = .certificate(summary, wasTrusted ? .noLongerTrusted : .firstVisit)
                } else {
                    step = .certificateHelp(wasTrusted: wasTrusted)
                }
            case .certificateRejected where !address.allowsFingerprintConfirmation:
                step = .certificateHelp()
            case .certificateChanged where stored == nil && summary != nil:
                let isTrusted = await tools.isTrusted(address)
                guard mine == attempt else { return }
                isPinned = false
                step = .certificate(summary!, .justChanged(isTrusted: isTrusted))
            case .certificateChanged(let old, let new):
                step = .certificateChanged(confirmed: old, shown: new)
            case let error:
                problem = .api(error)
            }
        }
    }

    func confirmCertificate() async {
        guard case .certificate(let summary, let reason) = step, let address, address.allowsFingerprintConfirmation else { return }
        await run { [self] mine in
            do {
                // Never against a pin that counts, one may have come from another window.
                let pin = try await countingPin(for: address)
                guard mine == attempt else { return }
                // What iOS trusts gets no pin, or every renewal would ask.
                if pin == nil { confirmed[address] = reason == .justChanged(isTrusted: true) ? nil : Fingerprint.normal(summary.sha256) }
            } catch {
                guard mine == attempt else { return }
                return problem = problem(for: error)
            }
            await inspect(address, mine)
        }
    }

    /// What a connection has to be checked against. A pin that counts comes before what was confirmed here.
    private func fingerprint(for address: ServerAddress) async throws -> String? {
        try await countingPin(for: address) ?? confirmed[address]
    }

    /// A stored pin counts only for a server in the list or an address with a login here. Any other one is left over
    /// and would lock the address for good. Throws if that cannot be found out.
    private func countingPin(for address: ServerAddress) async throws -> String? {
        try readList()
        guard let pin = try tools.pins.fingerprint(for: address) else { return nil }
        if listed(at: address) != nil { return pin }
        if await hasLogin(for: address) { return pin }
        // Then servers can be missing from the list.
        if app.servers.isSyncSwitchDamaged { throw ServerListError.keychain(errSecDecode) }
        return nil
    }

    /// The settings of a listed server have the step to accept another certificate.
    var listedServer: ServerRecord? { address.flatMap(listed) }

    /// That step for an address with a login here but no server in the list. Nil if the settings have it.
    func certificateCheck() -> CertificateCheck? {
        guard case .certificateChanged = step, let address, listedServer == nil else { return nil }
        return CertificateCheck(app: app, tools: tools, address: address)
    }

    // MARK: List

    /// Nil unless the server the user came from has moved to another address since.
    var earlierAddress: ServerAddress? { server.flatMap(app.servers.earlierAddress) }

    private func readList() throws(ServerListError) {
        let before = app.servers.servers
        try app.servers.reload()
        if app.servers.servers != before { app.serversChanged() }
    }

    private func listed(at address: ServerAddress) -> ServerRecord? { app.servers.servers.first { $0.address == address } }

    /// After a merge with a server from another device it has another ID at the same address.
    private func isTargetGone(from address: ServerAddress) -> Bool {
        guard let target else { return false }
        if let same = app.servers.servers.first(where: { $0.id == target.id }) { return same.address != address }
        return listed(at: address) == nil
    }

    // MARK: Access token

    func chooseToken() {
        // Also from the browser step, when the server refused to create a token.
        guard !isWorking, address != nil, step == .browser || step == .method(browserAvailable: browserAvailable) else { return }
        problem = nil
        step = .token
    }

    func signInWithToken() async {
        guard step == .token, let address else { return }
        if isListingLeft { return await listServer() }
        await run { [self] mine in
            let secret = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secret.isEmpty, secret.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return problem = .notAToken }
            let tokens: [TokenSummary]
            do {
                let client = APIClient(
                    address: address, credential: Credential.token(secret), isReadOnly: true, transport: try await transport(for: address)
                )
                guard let user = CurrentUser(raw: try await client.get("/api/users/current")) else { throw APIError.unexpectedResponse }
                guard mine == attempt else { return }
                userID = user.id
                // Only for the reminder, so no answer is no reason to stop.
                let answer = try? await client.get("/api/users/\(APIClient.pathComponent(user.id))/tokens")
                tokens = answer.map(TokenSummary.list) ?? []
            } catch {
                guard mine == attempt else { return }
                if error as? APIError == .forbidden { return problem = .serviceUserToken }
                return await report(error, for: address, mine)
            }
            guard mine == attempt else { return }
            tokenText = ""
            let login = StoredLogin(secret: secret, tokenID: nil, expiresAt: nil)
            if tokens.isEmpty {
                await commit { await save(login, for: address, until: $0) }
            } else {
                accepted = login
                step = .expiry(tokens)
            }
        }
    }

    /// Nil skips the question. A wrong answer only moves the reminder.
    func finish(choosing token: TokenSummary?) async {
        guard case .expiry = step, let address, let login = accepted else { return }
        await run { [self] _ in
            accepted = nil
            let dated = StoredLogin(secret: login.secret, tokenID: nil, expiresAt: token?.expiresAt)
            await commit { await save(dated, for: address, until: $0) }
        }
    }

    // MARK: Browser

    func chooseBrowser() {
        guard !isWorking, step == .method(browserAvailable: true) else { return }
        problem = nil
        step = .browser
    }

    func signInWithBrowser() async {
        guard step == .browser, let address else { return }
        if isListingLeft { return await listServer() }
        await run { [self] mine in
            // Before the user types a password for nothing.
            guard let days, TokenIssuer.allowedDays.contains(days) else { return problem = .token(.daysOutOfRange) }
            let transport: any HTTPTransport
            let browser: Credential
            do {
                let pin = try await fingerprint(for: address)
                guard mine == attempt else { return }
                // Confirmed meanwhile, in another window.
                guard pin == nil else {
                    (isPinned, browserAvailable) = (true, false)
                    step = .method(browserAvailable: false)
                    return
                }
                transport = tools.transport(address, nil)
                browser = try await browserLogin(transport).signIn(address: address)
            } catch {
                guard mine == attempt, error as? BrowserLoginError != .cancelled else { return }
                return await report(error, for: address, mine)
            }
            guard mine == attempt else { return }

            await commit { deadline in
                let issuer = TokenIssuer(transport: transport, deadline: deadline) { [self] in userID = $0 }
                do throws(TokenIssueError) {
                    let login = try await issuer.createToken(with: browser, days: days, address: address)
                    return await save(login, for: address, from: issuer, until: deadline)
                } catch {
                    problem = .token(error)
                    if case .refused = error { step = .token }
                    return nil
                }
            }
        }
    }

    private func browserLogin(_ transport: any HTTPTransport) -> BrowserLogin {
        BrowserLogin(
            transport: transport, sheet: tools.sheet, ports: tools.ports, timeout: tools.loginTimeout,
            untilUnlocked: { [unowned self] in await waitForUnlock() }
        )
    }

    /// False if the app was locked for too long.
    private func waitForUnlock() async -> Bool {
        guard app.phase.isLocked else { return true }
        let end = lockedAt + tools.lockLimit
        let unlock = Task { [app] in
            for await isLocked in Observations({ app.phase.isLocked }) where !isLocked { return }
        }
        let clock = Task {
            if (try? await Task.sleep(until: end, clock: .continuous)) != nil { unlock.cancel() }
        }
        await withTaskCancellationHandler { await unlock.value } onCancel: { unlock.cancel() }
        clock.cancel()
        // The clock is asked again, because no timer fires while the app sleeps.
        return !app.phase.isLocked && .now < end
    }

    // MARK: Saving

    private func hasLogin(for address: ServerAddress) async -> Bool {
        // Finds out without a prompt: iOS refuses to hand out a login that is there, and says so if there is none.
        let context = LAContext()
        context.interactionNotAllowed = true
        do {
            return try await tools.credentials.load(for: address, context: context) != nil
        } catch {
            return true
        }
    }

    /// A confirmed change. The connection it opens is none any more and has all the time it needs.
    private func commit(_ body: (WriteDeadline) async -> Task<Void, Never>?) async {
        isCommitting = true
        defer { isCommitting = false }
        await app.changes.run(body)?.value
    }

    /// The order matters if iOS ends the app in between: a pin without login and server means nothing, and a login
    /// without a server is replaced by the next one.
    private func save(_ login: StoredLogin, for address: ServerAddress, from issuer: TokenIssuer? = nil, until deadline: WriteDeadline) async -> Task<Void, Never>? {
        (oldTokenMayRemain, oldUserID) = (false, nil)
        let old = await app.openLogin(for: address)
        var hadLogin = old != nil
        if !hadLogin { hadLogin = await hasLogin(for: address) }
        // Nobody can tell whether it was a token of the app.
        let isOldUnreadable = hadLogin && old == nil

        let pin: String?
        do {
            pin = try await countingPin(for: address)
        } catch {
            return await giveUp(login, address, issuer)
        }
        guard !isTargetGone(from: address) else { return await giveUp(login, address, issuer, isServerGone: true) }
        let mine = confirmed[address]
        // The server that accepted the login showed another certificate than the one that counts by now.
        if let pin, let mine, pin != mine { return await giveUp(login, address, issuer) }
        do {
            if pin == nil {
                if let mine { try tools.pins.confirm(mine, for: address) } else { try tools.pins.remove(for: address) }
            }
            try tools.credentials.save(login, for: address)
        } catch {
            if pin == nil { removePin(address) }
            return await giveUp(login, address, issuer)
        }

        expiresAt = login.expiresAt
        clipboard = issuer == nil ? .mayHaveToken : .untouched
        // Only once the new login is safe.
        func cleanUp() async {
            guard isOldUnreadable || (old?.tokenID != nil && old?.secret != login.secret) else { return }
            // Noted before the attempt, so it is not lost if iOS ends the app in between.
            let wasNoted = app.mayHaveOldToken(at: address)
            app.noteOldToken(true, at: address)
            if isOldUnreadable { oldTokenMayRemain = true }
            await deleteToken(of: old, replacedBy: login, at: address, pin ?? mine, until: deadline)
            if !oldTokenMayRemain, !wasNoted { app.noteOldToken(false, at: address) }
        }
        guard let record = listed(at: address) ?? newRecord(for: address) else {
            if hadLogin {
                // The login from before is gone already, and the new one works.
                isListingLeft = true
                problem = .notListed
                await cleanUp()
                return nil
            }
            do {
                try tools.credentials.delete(for: address)
            } catch {
                SafeLog.event("login not removed")
            }
            if pin == nil { removePin(address) }
            return await giveUp(login, address, issuer)
        }
        app.servers.confirmAddress(of: record)
        let connection = open(record)
        await cleanUp()
        return connection
    }

    /// Once more, without another login.
    func listServer() async {
        guard isListingLeft, let address else { return }
        await run { [self] _ in
            isCommitting = true
            defer { isCommitting = false }
            guard let record = listed(at: address) ?? newRecord(for: address) else { return problem = .notListed }
            await open(record).value
        }
    }

    /// Nil if the list does not take it. A server that was only hidden here comes back with its name.
    private func newRecord(for address: ServerAddress) -> ServerRecord? {
        try? app.servers.add(ServerRecord(id: UUID(), name: address.host, address: address), keepingName: true)
    }

    /// The connection can take a while, and nothing has to wait for it.
    private func open(_ record: ServerRecord) -> Task<Void, Never> {
        isListingLeft = false
        reminder = expiresAt.map { tools.expiry.reminders(before: $0).isEmpty } == false ? .offered : .none
        problem = nil
        step = .done
        app.serversChanged()
        return Task { [app] in await app.select(record) }
    }

    /// Only a token the app made itself. A pasted one may be in use elsewhere, also when it is the same one again.
    private func deleteToken(of old: StoredLogin?, replacedBy new: StoredLogin, at address: ServerAddress, _ pin: String?, until deadline: WriteDeadline) async {
        guard let old, let id = old.tokenID, old.secret != new.secret else { return }
        let transport = tools.transport(address, pin)
        do throws(APIError) {
            try await TokenIssuer(transport: transport, deadline: deadline).deleteToken(id, with: .token(new.secret), address: address)
        } catch .notFound {
            // Revoked already, or it belongs to another user. Only then does it still work.
            let client = APIClient(address: address, credential: Credential.token(old.secret), isReadOnly: true, transport: transport)
                .limited(by: deadline)
            do throws(APIError) {
                oldUserID = CurrentUser(raw: try await client.get("/api/users/current"))?.id
                oldTokenMayRemain = true
            } catch {
                oldTokenMayRemain = error != .unauthorized
            }
        } catch {
            oldTokenMayRemain = true
        }
    }

    private func removePin(_ address: ServerAddress) {
        do {
            try tools.pins.remove(for: address)
        } catch {
            SafeLog.event("certificate pin not removed")
        }
    }

    private func giveUp(_ login: StoredLogin, _ address: ServerAddress, _ issuer: TokenIssuer?, isServerGone: Bool = false) async -> Task<Void, Never>? {
        var leftover: String?
        if let issuer {
            do {
                try await issuer.deleteOwnToken(login, address: address)
            } catch {
                leftover = issuer.name
            }
        }
        expiresAt = nil
        if isServerGone {
            step = .address
            problem = .serverGone(leftover: leftover)
        } else {
            if case .expiry = step { step = .token }
            problem = .notSaved(leftover: leftover)
        }
        return nil
    }

    // MARK: Reminder

    func remind() async {
        guard step == .done, let address, let expiresAt, reminder == .offered else { return }
        reminder = await tools.expiry.schedule(for: address, on: expiresAt) ? .scheduled : .refused
    }

    // MARK: Clipboard

    func clearClipboard() {
        guard clipboard == .mayHaveToken else { return }
        tools.clearClipboard()
        clipboard = .cleared
    }

    // MARK: Moving on

    func openListed(_ server: ServerRecord) async { await app.select(server) }

    func back() {
        guard !isCommitting else { return }
        stop()
        problem = nil
        tokenText = ""
        accepted = nil
        switch step {
        case .address, .done: break
        case .certificate, .certificateHelp, .certificateChanged, .method: step = .address
        case .browser, .token: step = .method(browserAvailable: browserAvailable)
        case .expiry: step = .token
        }
    }

    /// When the screens go away, whatever the reason.
    func leave() {
        hasLeft = true
        tokenText = ""
        accepted = nil
        // It finishes by itself.
        guard !isCommitting else { return }
        stop()
        confirmed = [:]
    }

    func appDidLock() {
        // Told on every return to the app, also while it is locked already.
        if !app.phase.isLocked { lockedAt = .now }
        tokenText = ""
        guard !isCommitting else { return }
        switch step {
        case .token: stop()
        case .expiry:
            stop()
            accepted = nil
            step = .token
        // A waiting browser login keeps waiting.
        default: break
        }
    }

    // MARK: Work

    private func run(_ body: @escaping (Int) async -> Void) async {
        guard !isWorking, !hasLeft else { return }
        attempt += 1
        let mine = attempt
        isWorking = true
        problem = nil
        let work = Task {
            // It may have been stopped before it began.
            if mine == attempt { await body(mine) }
        }
        self.work = work
        await work.value
        guard mine == attempt else { return }
        isWorking = false
        self.work = nil
    }

    private func stop() {
        attempt += 1
        work?.cancel()
        work = nil
        isWorking = false
    }

    private func transport(for address: ServerAddress) async throws -> any HTTPTransport {
        tools.transport(address, try await fingerprint(for: address))
    }

    private func report(_ error: any Error, for address: ServerAddress, _ mine: Int) async {
        let problem = problem(for: error)
        // Confirmed only here, so the way on is to look at the new one, not the warning for a saved server.
        if case .api(.certificateChanged) = problem, confirmed[address] != nil {
            tokenText = ""
            return await inspect(address, mine)
        }
        self.problem = problem
    }

    private func problem(for error: any Error) -> Problem {
        switch error {
        case let error as APIError: .api(error)
        case BrowserLoginError.connection(let error): .api(error)
        case let error as BrowserLoginError: .browser(error)
        case CertificatePinError.notAFingerprint: .certificateDamaged
        default: .storage
        }
    }
}
