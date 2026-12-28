import Foundation
import LocalAuthentication
import Observation

/// How long the app may be in the background before it locks. The raw value is in seconds.
enum LockDelay: Int, CaseIterable {
    case atOnce = 0
    case oneMinute = 60
    case fiveMinutes = 300
}

/// In the keychain, because the settings go when the app is deleted, and "At once" would come back as one minute.
struct LockDelayStore {
    let keychain: any KeychainAccess

    /// The shortest one if the keychain does not say.
    func read() -> LockDelay {
        let one = [kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as [String: Any]
        let (status, data) = keychain.read(Self.query.merging(one) { $1 })
        if status == errSecItemNotFound { return .oneMinute }
        guard status == errSecSuccess, let data, let seconds = Int(String(decoding: data, as: UTF8.self)) else { return .atOnce }
        return LockDelay(rawValue: seconds) ?? .atOnce
    }

    func write(_ delay: LockDelay) throws(CertificatePinError) {
        let data = [kSecValueData as String: Data(String(delay.rawValue).utf8)]
        var status = keychain.update(Self.query, with: data)
        if status == errSecItemNotFound {
            let access = [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            status = keychain.add(Self.query.merging(data) { $1 }.merging(access) { $1 })
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.superuser404.Carnelian.lock-delay",
        kSecAttrAccount as String: "delay",
        kSecAttrSynchronizable as String: false,
    ]
}

enum AuthenticationOutcome {
    case success
    /// By the user, or because iOS took the prompt away.
    case cancelled
    case noPasscode
    case failed
}

/// Face ID, Touch ID or the device passcode, behind a protocol so tests need none of them.
protocol Authenticating {
    func authenticate(_ context: LAContext) async -> AuthenticationOutcome
}

struct DeviceAuthenticator: Authenticating {
    func authenticate(_ context: LAContext) async -> AuthenticationOutcome {
        let reason = String(localized: "Unlock your saved server logins.", comment: "Reason in the system's Touch ID or passcode prompt when the app is unlocked.")
        // For the keychain, in case it asks once more.
        context.localizedReason = reason
        let code: Int? = await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { @Sendable isDone, error in
                continuation.resume(returning: isDone ? nil : (error as? NSError)?.code ?? LAError.authenticationFailed.rawValue)
            }
        }
        guard let code else { return .success }
        SafeLog.event("unlock refused", code: code)
        return switch LAError.Code(rawValue: code) {
        case .userCancel, .appCancel, .systemCancel, .invalidContext, .notInteractive: .cancelled
        case .passcodeNotSet: .noPasscode
        default: .failed
        }
    }
}

enum UnlockProblem {
    case noPasscode
    case notRecognized
}

/// Whether the app is open, and the authentication that opened it.
///
/// The time in the background is counted with `ContinuousClock`. It keeps running while the device sleeps,
/// and changing the date does not move it.
@Observable final class AppLock {
    enum State {
        case locked, unlocking, unlocked
    }

    private(set) var state = State.locked
    /// Why the last unlock failed. Nil after a cancel, the user knows about that one.
    private(set) var problem: UnlockProblem?
    var delay: LockDelay

    /// Runs on every lock, whatever caused it. Everything the unlock gave access to has to go here.
    @ObservationIgnored var onLock: () -> Void = {}

    /// Reads logins without another prompt, for as long as the app is open.
    var openContext: LAContext? { state == .unlocked ? context : nil }

    /// Also tells a late answer of an earlier unlock from the current one.
    @ObservationIgnored private var context: LAContext?
    /// A second prompt while the app is open.
    @ObservationIgnored private var renewal: LAContext?
    @ObservationIgnored private var leftAt: ContinuousClock.Instant?
    @ObservationIgnored private var mayAskByItself = true
    @ObservationIgnored private let authenticator: any Authenticating
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    init(
        delay: LockDelay,
        authenticator: any Authenticating = DeviceAuthenticator(),
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.delay = delay
        self.authenticator = authenticator
        self.now = now
    }

    func didEnterBackground() {
        mayAskByItself = true
        // A second notice must not restart the time.
        if leftAt == nil { leftAt = now() }
        // Without waiting for the return, so the login does not stay in memory.
        if delay == .atOnce { lock() }
    }

    /// Does nothing if the app was not in the background.
    func willEnterForeground() {
        guard let leftAt else { return }
        self.leftAt = nil
        if leftAt.duration(to: now()) >= .seconds(delay.rawValue) {
            lock()
        } else if state == .unlocked {
            // A later lock did not come from this trip.
            mayAskByItself = false
        }
    }

    func unlock() async {
        guard state == .locked else { return }
        mayAskByItself = false
        problem = nil
        state = .unlocking
        let context = LAContext()
        self.context = context
        let outcome = await authenticator.authenticate(context)
        guard self.context === context else { return }
        if outcome == .success {
            state = .unlocked
            return
        }
        drop(context)
        problem = switch outcome {
        case .noPasscode: .noPasscode
        case .failed: .notRecognized
        case .success, .cancelled: nil
        }
    }

    /// For the lock screen. Asks once each time the app comes to the front. After a cancel the user has to
    /// ask for the next prompt.
    func unlockByItself() async {
        guard mayAskByItself, leftAt == nil else { return }
        await unlock()
    }

    /// Asks again while the app stays open, and swaps the context if that worked. Cancelling keeps the old one.
    func renew(ifStillWanted isWanted: () -> Bool) async -> Bool {
        guard state == .unlocked, renewal == nil else { return false }
        let fresh = LAContext()
        renewal = fresh
        let outcome = await authenticator.authenticate(fresh)
        // A lock has invalidated it already.
        guard renewal === fresh else { return false }
        renewal = nil
        guard outcome == .success, isWanted() else {
            fresh.invalidate()
            return false
        }
        context?.invalidate()
        context = fresh
        return true
    }

    func lock() {
        problem = nil
        renewal?.invalidate()
        renewal = nil
        drop(context)
        onLock()
    }

    private func drop(_ context: LAContext?) {
        context?.invalidate()
        self.context = nil
        state = .locked
    }
}
