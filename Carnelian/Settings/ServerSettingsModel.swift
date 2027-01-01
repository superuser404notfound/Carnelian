import Foundation
import NetBirdKit
import Observation

/// The settings of one server, for one showing of the screen.
@Observable final class ServerSettingsModel {
    enum Problem: Equatable {
        case notRenamed
        case readOnlyNotChanged
        case notRemoved
        /// The server stays until the user decides about the token.
        case tokenLeft(SignOutProblem)
        case signOut(SignOutProblem)
    }

    var name: String
    private(set) var problem: Problem?
    /// On the screen now. An answer can lead to the next question.
    var question: ChangeWarning?
    /// Nil until it was read.
    private(set) var login: LoginState?
    private(set) var reminder = ConnectModel.Reminder.none

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let tools: ConnectTools
    @ObservationIgnored private let opened: ServerRecord
    /// Addresses the server had before, where this device still has a login.
    @ObservationIgnored private var earlierLogins: [ServerAddress] = []
    /// The latest one counts if two overlap.
    @ObservationIgnored private var loads = 0

    init(app: AppModel, tools: ConnectTools, server: ServerRecord) {
        self.app = app
        self.tools = tools
        opened = server
        name = server.name
    }

    /// As the list has it now, nil once it is gone. After a merge with a server from another device it has another ID.
    var server: ServerRecord? {
        let list = app.servers.servers
        return list.first { $0.id == opened.id } ?? list.first { $0.address == opened.address }
    }

    private var nameInText: String { (server?.name ?? opened.name).withBreakPoints }

    // MARK: Name

    private var newName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canRename: Bool { !newName.isEmpty && newName != server?.name }

    func rename() {
        guard canRename, let server else { return }
        do throws(ServerListError) {
            try app.rename(server, to: newName)
            name = newName
            problem = nil
        } catch {
            problem = .notRenamed
        }
    }

    // MARK: Read-only

    var isReadOnly: Bool {
        get { server.map(app.isReadOnly) ?? true }
        set {
            guard let server else { return }
            do throws(CertificatePinError) {
                try app.setReadOnly(newValue, for: server)
                if problem == .readOnlyNotChanged { problem = nil }
            } catch {
                problem = .readOnlyNotChanged
            }
        }
    }

    // MARK: Login

    /// For as long as the page is there. A locked app cannot read the login, and after a merge the server can have
    /// another address.
    func followLogin() async {
        var last: (ServerAddress?, Bool)?
        for await (address, isLocked) in Observations({ [self] in (server?.address, app.phase.isLocked) }) {
            if let last, last == (address, isLocked) { continue }
            last = (address, isLocked)
            await loadLogin()
        }
    }

    func loadLogin() async {
        guard let server else { return }
        loads += 1
        let mine = loads
        let logins = await readLogins(of: server)
        guard mine == loads else { return }
        // Without waiting for the notifications.
        (login, earlierLogins) = logins
        var reminder = ConnectModel.Reminder.none
        if case .signedIn(_, let expiresAt?) = login, !tools.expiry.reminders(before: expiresAt).isEmpty {
            reminder = await tools.expiry.isScheduled(for: server.address) ? .scheduled : .offered
        }
        guard mine == loads else { return }
        self.reminder = reminder
    }

    private func readLogins(of server: ServerRecord) async -> (LoginState, [ServerAddress]) {
        let login = await app.loginState(of: server)
        var earlier: [ServerAddress] = []
        for address in app.servers.otherAddresses(of: server) {
            let old = ServerRecord(id: server.id, name: server.name, address: address)
            if await app.loginState(of: old) != .signedOut { earlier.append(address) }
        }
        return (login, earlier)
    }

    func remind() async {
        guard let server, case .signedIn(_, let expiresAt?) = login else { return }
        reminder = await tools.expiry.schedule(for: server.address, on: expiresAt) ? .scheduled : .refused
    }

    var mayHaveOldToken: Bool { server.map { app.mayHaveOldToken(at: $0.address) } ?? false }

    func confirmOldTokenNotice() {
        if let server { app.noteOldToken(false, at: server.address) }
    }

    /// Where an older token of this app can be deleted. Nobody kept whose it is.
    var oldTokenPlace: TokenPlace { TokenPlace(at: (server ?? opened).address, of: .unknown, app: app, pins: tools.pins) }

    /// Where the token of this device can be deleted. The list in the app does not delete the one it made itself, and
    /// without the login nobody knows which one it is.
    private func tokenPlace(at address: ServerAddress? = nil) -> TokenPlace {
        TokenPlace(at: address ?? (server ?? opened).address, of: .sessionUser, isInApp: isPasted, app: app, pins: tools.pins)
    }

    /// Otherwise the token can have been deleted without this device knowing it.
    private var isLoginWorking: Bool { app.workingSession(at: (server ?? opened).address) != nil }

    private var isPasted: Bool {
        if case .signedIn(isOwnToken: false, _) = login { true } else { false }
    }

    /// The first answer is the one that leaves nothing behind.
    func signOutWarning() -> ChangeWarning {
        let name = nameInText
        let title = LocalizedStringResource("Sign out of \(name)?", comment: "Title of a question. The placeholder is the name of a server.")
        guard case .signedIn(isOwnToken: true, _) = login else {
            return ChangeWarning(
                title: title,
                consequence: LocalizedStringResource(paragraphs: [
                    isPasted && isLoginWorking
                        ? LocalizedStringResource("This device forgets the login for \(name). The access token stays valid on the server until it expires or somebody deletes it.", comment: "Text of the question before signing out. The placeholder is the name of a server.")
                        : LocalizedStringResource("This device forgets the login for \(name). The access token may stay valid on the server until it expires or somebody deletes it.", comment: "Text of the question before signing out, if nobody knows whether the token still works. The placeholder is the name of a server."),
                    tokenPlace().text,
                ]),
                selfLockout: nil,
                actionTitle: LocalizedStringResource("Sign out", comment: "Button that deletes the login for a server on this device."),
                perform: { [self] in await signOut(deletingToken: false) }
            )
        }
        return ChangeWarning(
            title: title,
            consequence: LocalizedStringResource("This device forgets the login for \(name). Carnelian made its own access token for it. If you keep the token, it stays valid on the server until it expires.", comment: "Text of the question before signing out, when the app can delete its access token on the server too. The placeholder is the name of a server."),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Sign out and delete the token", comment: "Button that deletes the login on this device and the app's access token on the server."),
            perform: { [self] in await signOut(deletingToken: true) },
            alternative: .init(
                title: LocalizedStringResource("Sign out and keep the token", comment: "Button that deletes the login on this device but leaves the app's access token on the server.")
            ) { [self] in await signOut(deletingToken: false) }
        )
    }

    private func signOut(deletingToken: Bool) async {
        guard let server else { return }
        do throws(SignOutProblem) {
            try await app.signOut(of: server, deletingToken: deletingToken)
            problem = nil
        } catch {
            problem = .signOut(error)
        }
        await loadLogin()
    }

    // MARK: Certificate

    /// Whether the user confirmed a certificate for this server. If the keychain does not say, the step says so.
    ///
    /// It stays true while the settings are open. Confirming a certificate that iOS trusts removes the stored one, and
    /// the page with the result would go with its row.
    var hasConfirmedCertificate: Bool {
        guard let server else { return false }
        if certificateAddress == server.address { return true }
        do {
            guard try tools.pins.fingerprint(for: server.address) != nil else { return false }
        } catch {
            return true
        }
        certificateAddress = server.address
        return true
    }
    @ObservationIgnored private var certificateAddress: ServerAddress?

    func certificateCheck() -> CertificateCheck {
        CertificateCheck(app: app, tools: tools, address: (server ?? opened).address)
    }

    // MARK: Removing

    /// Reads the login first, the page may not have done it yet.
    func askToRemove() async {
        guard let server else { return }
        (login, earlierLogins) = await readLogins(of: server)
        question = removeWarning()
    }

    /// Says what happens to the token. The app deletes only its own.
    func removeWarning() -> ChangeWarning {
        let name = nameInText
        var deletesToken = false
        var sentences: [LocalizedStringResource]
        switch login {
        case .signedIn(isOwnToken: true, _):
            deletesToken = true
            sentences = [LocalizedStringResource("This device forgets \(name) with its login and its settings. Carnelian also deletes the access token it made for itself on the server.", comment: "Text of the question before removing a server. The placeholder is its name.")]
        case .signedIn(isOwnToken: false, _):
            sentences = [
                isLoginWorking
                    ? LocalizedStringResource("This device forgets \(name) with its login and its settings. The access token you pasted stays valid on the server until it expires or somebody deletes it.", comment: "Text of the question before removing a server, when the user pasted the access token. The placeholder is its name.")
                    : LocalizedStringResource("This device forgets \(name) with its login and its settings. The access token you pasted may stay valid on the server until it expires or somebody deletes it.", comment: "Text of the question before removing a server, when the user pasted the access token and nobody knows whether it still works. The placeholder is its name."),
                tokenPlace().text,
            ]
        case .signedOut:
            sentences = [LocalizedStringResource("This device forgets \(name) and its settings. You are not signed in here, so nothing changes on the server.", comment: "Text of the question before removing a server without a login on this device. The placeholder is its name.")]
        case .unreadable, nil:
            sentences = [LocalizedStringResource("This device forgets \(name) with its login and its settings. It does not hand out the login at the moment, so Carnelian cannot delete the access token. The token may stay valid on the server until it expires or somebody deletes it.", comment: "Text of the question before removing a server, when the device's keychain does not hand out the login. The placeholder is the name of the server. 'It' in the second sentence is this device. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people."), tokenPlace().text]
        }
        for address in earlierLogins {
            // The app does not go there any more, so it cannot delete the token.
            sentences.append(LocalizedStringResource("This device also forgets the login for the earlier address \(address.origin.withBreakPoints). The access token of that login may stay valid there until it expires or somebody deletes it.", comment: "In the question before removing a server whose address has changed. The placeholder is the address it had before."))
            sentences.append(tokenPlace(at: address).text)
        }
        var everywhere: ChangeWarning.Alternative?
        if app.servers.isSyncOn {
            sentences.append(LocalizedStringResource("If you remove it from all devices, your other devices forget it too. The access tokens of your other devices stay valid on the server.", comment: "In the question before removing a server, while the list syncs through iCloud."))
            everywhere = .init(
                title: LocalizedStringResource("Remove from all devices", comment: "Button that removes a server from the list on every device of the user. 'Remove' takes the server off the list in the app. The NetBird server itself is not deleted.")
            ) { [self] in await remove(everywhere: true, deletingToken: deletesToken) }
        }
        return ChangeWarning(
            title: LocalizedStringResource("Remove \(name)?", comment: "Title of a question. The placeholder is the name of a server. 'Remove' takes the server off the list in the app. The NetBird server itself is not deleted."),
            consequence: LocalizedStringResource(paragraphs: Self.once(sentences)),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Remove from this device", comment: "Button that removes a server from the list on this device only. 'Remove' takes the server off the list in the app. The NetBird server itself is not deleted."),
            perform: { [self] in await remove(everywhere: false, deletingToken: deletesToken) },
            alternative: everywhere
        )
    }

    /// Two tokens can have the same place.
    private static func once(_ sentences: [LocalizedStringResource]) -> [LocalizedStringResource] {
        var seen: Set<String> = []
        return sentences.filter { seen.insert(String(localized: $0)).inserted }
    }

    /// The token could not be deleted, and only the user can decide to leave it behind.
    private func keepTokenWarning(_ reason: SignOutProblem, everywhere: Bool) -> ChangeWarning {
        let name = nameInText
        return ChangeWarning(
            title: LocalizedStringResource("Remove \(name) and keep the token?", comment: "Title of a question, after the app's access token could not be deleted. The placeholder is the name of a server. 'Remove' takes the server off the list in the app. The NetBird server itself is not deleted."),
            consequence: LocalizedStringResource(paragraphs: [
                ServerProblemView.reason(reason),
                everywhere
                    ? LocalizedStringResource("You can still remove \(name) from all your devices. If the token was not deleted, it stays valid on the server until it expires or somebody deletes it.", comment: "Text of the question whether to remove a server although the app's access token could not be deleted. The placeholder is the name of the server.")
                    : LocalizedStringResource("You can still remove \(name) from this device. If the token was not deleted, it stays valid on the server until it expires or somebody deletes it.", comment: "Text of the question whether to remove a server although the app's access token could not be deleted. The placeholder is the name of the server."),
                tokenPlace().text,
            ]),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Remove and keep the token", comment: "Button that removes a server but leaves the app's access token on it. 'Remove' takes the server off the list in the app. The NetBird server itself is not deleted."),
            perform: { [self] in await remove(everywhere: everywhere, deletingToken: false) }
        )
    }

    private func remove(everywhere: Bool, deletingToken: Bool) async {
        guard let server else { return }
        do throws(RemovalProblem) {
            try await app.remove(server, everywhere: everywhere, deletingToken: deletingToken)
            problem = nil
        } catch {
            switch error {
            case .token(let reason):
                problem = .tokenLeft(reason)
                question = keepTokenWarning(reason, everywhere: everywhere)
            case .list:
                problem = .notRemoved
            }
            await loadLogin()
        }
    }
}
