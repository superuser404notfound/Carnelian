import Foundation
import LocalAuthentication
import NetBirdKit
import Security

/// A personal access token. `tokenID` is only set for a token the app created itself, and only such a token
/// may be deleted on the server when signing out.
nonisolated struct StoredLogin: Codable, Equatable {
    let secret: String
    let tokenID: String?
    let expiresAt: Date?
}

// Without these, printing or dumping a login, or anything that holds one, writes out the secret.
extension StoredLogin: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    nonisolated var description: String { "StoredLogin(hidden)" }
    nonisolated var debugDescription: String { description }
    nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
}

nonisolated enum CredentialError: Error, Equatable {
    case noPasscode
    case cancelled
    case failed(OSStatus)
}

nonisolated protocol CredentialStoring: Sendable {
    /// Replaces an earlier login for the same address, without asking the user.
    func save(_ login: StoredLogin, for address: ServerAddress) throws(CredentialError)
    /// Asks for Face ID, Touch ID or the passcode unless the context already did. Nil means signed out.
    /// Cancelling the task invalidates the context and with it the prompt.
    func load(for address: ServerAddress, context: LAContext) async throws(CredentialError) -> StoredLogin?
    func delete(for address: ServerAddress) throws(CredentialError)
}

/// One login per server address, only on this device and only after Face ID, Touch ID or the passcode.
///
/// iOS asks the user before it changes such an item, but not before it adds or deletes one. So a login is
/// replaced by adding the new one in a second place and deleting the old one afterwards. If both places are
/// taken because that was interrupted, `.second` counts.
nonisolated struct CredentialStore: CredentialStoring {
    private enum Place: String {
        case first = "de.superuser404.Carnelian.logins"
        case second = "de.superuser404.Carnelian.logins.second"
    }

    private let keychain: any KeychainAccess
    private let hasPasscode: @Sendable () -> Bool

    init(
        keychain: any KeychainAccess = SystemKeychain(),
        hasPasscode: @escaping @Sendable () -> Bool = CredentialStore.isPasscodeSet
    ) {
        self.keychain = keychain
        self.hasPasscode = hasPasscode
    }

    static func isPasscodeSet() -> Bool {
        var error: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) { return true }
        return error?.code != LAError.passcodeNotSet.rawValue
    }

    func save(_ login: StoredLogin, for address: ServerAddress) throws(CredentialError) {
        guard let data = try? JSONEncoder().encode(login) else { throw .failed(errSecParam) }
        var failure: Unmanaged<CFError>?
        guard let protection = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, &failure
        ) else {
            let code = failure.map { CFErrorGetCode($0.takeRetainedValue()) }
            throw .failed(code.flatMap(OSStatus.init(exactly:)) ?? errSecParam)
        }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessControl as String: protection,
        ]
        func add(_ place: Place) -> OSStatus {
            keychain.add(query(place, address).merging(values) { $1 })
        }

        let status = add(.second)
        if status == errSecSuccess {
            // The new login counts from here on. A leftover in `.first` is ignored and goes with the next save.
            let status = remove(.first, address)
            if status != errSecSuccess { SafeLog.event("old login not deleted", code: Int(status)) }
            return
        }
        guard status == errSecDuplicateItem else { throw saveError(status) }

        // The login that counts is in `.second`, so the new one takes over when that is gone.
        let cleared = remove(.first, address)
        guard cleared == errSecSuccess else { throw saveError(cleared) }
        let added = add(.first)
        guard added == errSecSuccess else { throw saveError(added) }
        let removed = remove(.second, address)
        guard removed == errSecSuccess else {
            _ = remove(.first, address)
            throw saveError(removed)
        }
    }

    func load(for address: ServerAddress, context: LAContext) async throws(CredentialError) -> StoredLogin? {
        // LAContext is not marked Sendable, but it may be invalidated from any thread, and the caller waits here.
        nonisolated(unsafe) let context = context
        let result = await withTaskCancellationHandler {
            // The keychain blocks its thread for as long as the prompt is open, so not a thread of the
            // cooperative pool either.
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result { () throws(CredentialError) in
                        try read(address, context)
                    })
                }
            }
        } onCancel: {
            context.invalidate()
        }
        return try result.get()
    }

    func delete(for address: ServerAddress) throws(CredentialError) {
        // `.first` goes first. The other way round, a failure in between would bring back an older login.
        for place in [Place.first, .second] {
            let status = remove(place, address)
            guard status == errSecSuccess else { throw .failed(status) }
        }
    }

    private func read(_ address: ServerAddress, _ context: LAContext) throws(CredentialError) -> StoredLogin? {
        // `.second` again at the end, in case a save moved the login there after the first look.
        for place in [Place.second, .first, .second] {
            var query = query(place, address)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = context
            let (status, data) = keychain.read(query)
            switch status {
            case errSecSuccess:
                // Damaged counts as signed out, signing in again replaces it.
                return data.flatMap { try? JSONDecoder().decode(StoredLogin.self, from: $0) }
            case errSecItemNotFound:
                continue
            case errSecUserCanceled:
                throw .cancelled
            default:
                // Removing the passcode destroys the key of these items for good.
                guard hasPasscode() else { return nil }
                // iOS does not say why nobody was authenticated. Most of the time the prompt was taken away.
                throw status == errSecAuthFailed ? .cancelled : .failed(status)
            }
        }
        return nil
    }

    private func remove(_ place: Place, _ address: ServerAddress) -> OSStatus {
        let status = keychain.delete(query(place, address))
        return status == errSecItemNotFound ? errSecSuccess : status
    }

    private func saveError(_ status: OSStatus) -> CredentialError {
        hasPasscode() ? .failed(status) : .noPasscode
    }

    private func query(_ place: Place, _ address: ServerAddress) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: place.rawValue,
            kSecAttrAccount as String: address.origin,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
