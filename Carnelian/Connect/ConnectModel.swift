import Foundation
import LocalAuthentication
import NetBirdKit
import Observation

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
    var expiry = TokenExpiry()
}

/// The way from an address to a saved login, for one presentation of the screens.
///
/// The order is fixed: the address, then the certificate, and only then anything with a login. The login is saved once
/// the server has accepted it.
@Observable final class ConnectModel: Identifiable, LockObserving {
    enum Step: Equatable {
        case address
        case certificate(CertificateSummary)
        /// iOS refuses this certificate at this address, whatever the user confirms.
        case certificateHelp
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
        case notAToken
        case api(APIError)
        case browser(BrowserLoginError)
        case token(TokenIssueError)
        /// The login was accepted but not saved. The name is that of a new token that is still on the server.
        case notSaved(leftover: String?)
    }

    enum Reminder {
        case none, offered, scheduled, refused
    }

    private(set) var step = Step.address
    private(set) var problem: Problem?
    private(set) var isWorking = false
    /// A token is being created or saved. Stopping now could leave one behind that nobody knows of.
    private(set) var isCommitting = false
    private(set) var reminder = Reminder.none
    private(set) var expiresAt: Date?

    var addressText = ""
    /// Dropped when the step is left and when the app locks.
    var tokenText = ""
    var days: Int? = 90

    /// The server that gets a login, if the user came from there.
    let server: ServerRecord?
    /// The address that was checked last.
    private(set) var address: ServerAddress?
    /// Whether the user confirmed the certificate, so the browser will warn about it.
    private(set) var isPinned = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let tools: ConnectTools
    /// Accepted by the server, waiting for the answer about its expiry.
    @ObservationIgnored private var accepted: StoredLogin?
    /// Confirmed in this presentation, for a server that is not saved yet.
    @ObservationIgnored private var newPin: ServerAddress?
    @ObservationIgnored private var browserAvailable = false
    @ObservationIgnored private var hasLeft = false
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
            if server == nil, let listed = app.servers.servers.first(where: { $0.address == address }) {
                let hasLogin = await hasLogin(for: address)
                guard mine == attempt else { return }
                if hasLogin { return problem = .alreadyListed(listed) }
            }
            if address != newPin { discardPin() }
            self.address = address
            await inspect(address, mine)
        }
    }

    /// Nothing in here carries a login.
    private func inspect(_ address: ServerAddress, _ mine: Int) async {
        let pin: String?
        do {
            pin = try tools.pins.fingerprint(for: address)
        } catch {
            // Taking this for "no pin yet" would offer a changed certificate as if it were the first one.
            return problem = .storage
        }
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
            let isOffered = try await browserLogin(transport).isOffered(at: address)
            guard mine == attempt else { return }
            browserAvailable = isOffered
            step = .method(browserAvailable: isOffered)
        } catch {
            guard mine == attempt else { return }
            switch error as? APIError ?? .unreachable {
            case .certificateRejected where !address.allowsFingerprintConfirmation:
                step = .certificateHelp
            case .certificateRejected where pin == nil && summary != nil:
                step = .certificate(summary!)
            case .certificateChanged(let old, let new):
                step = .certificateChanged(confirmed: old, shown: new)
            case let error:
                problem = .api(error)
            }
        }
    }

    func confirmCertificate() async {
        guard case .certificate(let summary) = step, let address, address.allowsFingerprintConfirmation else { return }
        await run { [self] mine in
            do {
                // Never over another pin, one may have come from another window.
                if try tools.pins.fingerprint(for: address) == nil {
                    try tools.pins.confirm(summary.sha256, for: address)
                    newPin = address
                }
            } catch {
                return problem = .storage
            }
            await inspect(address, mine)
        }
    }

    private func discardPin() {
        guard let address = newPin else { return }
        newPin = nil
        guard !app.servers.servers.contains(where: { $0.address == address }) else { return }
        do {
            try tools.pins.remove(for: address)
        } catch {
            SafeLog.event("certificate pin not removed")
        }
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
        await run { [self] mine in
            let secret = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secret.isEmpty, secret.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return problem = .notAToken }
            let tokens: [TokenSummary]
            do {
                let client = APIClient(
                    address: address, credential: Credential.token(secret), isReadOnly: true, transport: try transport(for: address)
                )
                guard let user = CurrentUser(raw: try await client.get("/api/users/current")) else { throw APIError.unexpectedResponse }
                guard mine == attempt else { return }
                // Only for the reminder, so no answer is no reason to stop.
                let answer = try? await client.get("/api/users/\(APIClient.pathComponent(user.id))/tokens")
                tokens = answer.map(TokenSummary.list) ?? []
            } catch {
                guard mine == attempt else { return }
                return problem = problem(for: error)
            }
            guard mine == attempt else { return }
            tokenText = ""
            let login = StoredLogin(secret: secret, tokenID: nil, expiresAt: nil)
            if tokens.isEmpty {
                await save(login, for: address)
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
            await save(StoredLogin(secret: login.secret, tokenID: nil, expiresAt: token?.expiresAt), for: address)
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
        await run { [self] mine in
            // Before the user types a password for nothing.
            guard let days, TokenIssuer.allowedDays.contains(days) else { return problem = .token(.daysOutOfRange) }
            let transport: any HTTPTransport
            let browser: Credential
            do {
                transport = try self.transport(for: address)
                browser = try await browserLogin(transport).signIn(address: address)
            } catch {
                guard mine == attempt, error as? BrowserLoginError != .cancelled else { return }
                return problem = problem(for: error)
            }
            guard mine == attempt else { return }

            isCommitting = true
            defer { isCommitting = false }
            let issuer = TokenIssuer(transport: transport)
            do throws(TokenIssueError) {
                let login = try await issuer.createToken(with: browser, days: days, address: address)
                await save(login, for: address, from: issuer)
            } catch {
                problem = .token(error)
                if case .refused = error { step = .token }
            }
        }
    }

    private func browserLogin(_ transport: any HTTPTransport) -> BrowserLogin {
        BrowserLogin(
            transport: transport, sheet: tools.sheet, ports: tools.ports, timeout: tools.loginTimeout,
            untilUnlocked: { [app] in
                for await isLocked in Observations({ app.phase.isLocked }) where !isLocked { return }
            }
        )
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

    private func save(_ login: StoredLogin, for address: ServerAddress, from issuer: TokenIssuer? = nil) async {
        isCommitting = true
        defer { isCommitting = false }
        let hadLogin = await hasLogin(for: address)
        do {
            try tools.credentials.save(login, for: address)
        } catch {
            return await giveUp(login, address, issuer)
        }
        let record: ServerRecord
        do {
            // By the address, the list may have changed since this screen opened.
            record = try app.servers.servers.first { $0.address == address }
                ?? app.servers.add(ServerRecord(id: UUID(), name: address.host, address: address))
        } catch {
            // The login from before is gone already, and the new one works.
            if hadLogin { return problem = .notSaved(leftover: nil) }
            do {
                try tools.credentials.delete(for: address)
            } catch {
                SafeLog.event("login not removed")
            }
            return await giveUp(login, address, issuer)
        }

        newPin = nil
        expiresAt = login.expiresAt
        reminder = login.expiresAt.map { tools.expiry.reminders(before: $0).isEmpty } == false ? .offered : .none
        problem = nil
        step = .done
        app.serversChanged()
        await app.select(record)
    }

    private func giveUp(_ login: StoredLogin, _ address: ServerAddress, _ issuer: TokenIssuer?) async {
        var leftover: String?
        if let issuer {
            do {
                try await issuer.deleteOwnToken(login, address: address)
            } catch {
                leftover = issuer.name
            }
        }
        if case .expiry = step { step = .token }
        problem = .notSaved(leftover: leftover)
        if hasLeft { discardPin() }
    }

    // MARK: Reminder

    func remind() async {
        guard step == .done, let address, let expiresAt, reminder == .offered else { return }
        reminder = await tools.expiry.schedule(for: address, on: expiresAt) ? .scheduled : .refused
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
        // It finishes by itself, and takes the pin along if nothing was saved.
        guard !isCommitting else { return }
        stop()
        discardPin()
    }

    func appDidLock() {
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
        let work = Task { await body(mine) }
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

    private func transport(for address: ServerAddress) throws -> any HTTPTransport {
        tools.transport(address, try tools.pins.fingerprint(for: address))
    }

    private func problem(for error: any Error) -> Problem {
        switch error {
        case let error as APIError: .api(error)
        case BrowserLoginError.connection(let error): .api(error)
        case let error as BrowserLoginError: .browser(error)
        default: .storage
        }
    }
}
