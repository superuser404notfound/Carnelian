import NetBirdKit
import Observation

/// The way to accept another certificate than the one the user confirmed. A step of its own, away from the warning.
@Observable final class CertificateCheck: Identifiable, LockObserving {
    enum State: Equatable {
        case waiting
        case looking
        /// The confirmed one, or one that iOS trusts by itself.
        case unchanged
        case changed(confirmed: String, shown: String)
        case replaced
        case failed(APIError)
        /// The keychain did not hand out or keep the certificate.
        case storage
        /// What the device stored is no fingerprint, and trying again does not change that.
        case damaged
    }

    private(set) var state = State.waiting
    let address: ServerAddress
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let tools: ConnectTools
    @ObservationIgnored private var work: Task<State, Never>?

    init(app: AppModel, tools: ConnectTools, address: ServerAddress) {
        self.app = app
        self.tools = tools
        self.address = address
        app.observeLocks(self)
    }

    /// Asks the server without a login. Not while the app is locked, and a lock stops it.
    func look() async {
        guard state != .looking, !app.phase.isLocked else { return }
        state = .looking
        let work = Task { await answer() }
        self.work = work
        let answer = await work.value
        guard self.work == work else { return }
        self.work = nil
        state = answer
    }

    func appDidLock() {
        guard let work else { return }
        work.cancel()
        self.work = nil
        state = .waiting
    }

    private func answer() async -> State {
        do {
            let pin = try tools.pins.fingerprint(for: address)
            // Before the request, because it waits while iOS asks about the local network.
            _ = try await tools.certificate(address)
            _ = try await OpenRequests(address: address, transport: tools.transport(address, pin)).get("/api/instance")
            return .unchanged
        } catch APIError.certificateChanged(let old, let new) where address.allowsFingerprintConfirmation {
            return .changed(confirmed: old, shown: new)
        } catch let error as CertificatePinError {
            return state(for: error)
        } catch {
            return .failed(error as? APIError ?? .unreachable)
        }
    }

    private func state(for error: CertificatePinError) -> State { error == .notAFingerprint ? .damaged : .storage }

    /// Only after the user confirmed exactly these two fingerprints.
    func replace() async {
        guard case .changed(let confirmed, let shown) = state else { return }
        do throws(CertificatePinError) {
            // Another window may have been first.
            guard try tools.pins.fingerprint(for: address) == Fingerprint.normal(confirmed) else { return await look() }
            try tools.pins.confirm(shown, for: address)
        } catch {
            state = state(for: error)
            return
        }
        state = .replaced
        await app.reopen(address)
    }
}
