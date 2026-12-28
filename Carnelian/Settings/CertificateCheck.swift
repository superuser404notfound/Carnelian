import NetBirdKit
import Observation

/// The way to accept another certificate than the one the user confirmed. A step of its own, away from the warning.
@Observable final class CertificateCheck: Identifiable {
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
    }

    private(set) var state = State.waiting
    let address: ServerAddress
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let tools: ConnectTools

    init(app: AppModel, tools: ConnectTools, address: ServerAddress) {
        self.app = app
        self.tools = tools
        self.address = address
    }

    /// Asks the server without a login.
    func look() async {
        guard state != .looking else { return }
        state = .looking
        do {
            let pin = try tools.pins.fingerprint(for: address)
            // Before the request, because it waits while iOS asks about the local network.
            _ = try await tools.certificate(address)
            _ = try await OpenRequests(address: address, transport: tools.transport(address, pin)).get("/api/instance")
            state = .unchanged
        } catch APIError.certificateChanged(let old, let new) where address.allowsFingerprintConfirmation {
            state = .changed(confirmed: old, shown: new)
        } catch is CertificatePinError {
            state = .storage
        } catch {
            state = .failed(error as? APIError ?? .unreachable)
        }
    }

    /// Only after the user confirmed exactly these two fingerprints.
    func replace() async {
        guard case .changed(let confirmed, let shown) = state else { return }
        do throws(CertificatePinError) {
            // Another window may have been first.
            guard try tools.pins.fingerprint(for: address) == Fingerprint.normal(confirmed) else { return await look() }
            try tools.pins.confirm(shown, for: address)
        } catch {
            state = .storage
            return
        }
        state = .replaced
        await app.reopen(address)
    }
}
