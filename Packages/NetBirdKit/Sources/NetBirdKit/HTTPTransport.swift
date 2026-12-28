import Foundation
import Security
import Synchronization

/// Puts one request on the wire. It may throw an `APIError` of its own, which the client passes on unchanged.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Talks to one address and to nobody else. After a pin was confirmed or removed, make a new one.
public final class URLSessionTransport: HTTPTransport {
    private let address: ServerAddress
    private let pinnedFingerprint: String?
    private let session: URLSession

    public init(address: ServerAddress, pinnedFingerprint: String?) {
        self.address = address
        self.pinnedFingerprint = pinnedFingerprint
        session = URLSession(configuration: Self.configuration())
    }

    // Without this the session and its open connections outlive the transport.
    deinit { session.finishTasksAndInvalidate() }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return configuration
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, address.isOrigin(of: url) else { throw APIError.unexpectedResponse }

        let rules = RequestRules(address: address, pinnedFingerprint: pinnedFingerprint)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: rules)
        } catch {
            // A refusal cancels the task, so URLSession reports it like a cancellation by the caller.
            throw rules.refusal ?? meaning(of: error, for: request, under: rules) ?? error
        }
        if let refusal = rules.refusal { throw refusal }
        guard let response = response as? HTTPURLResponse else { throw APIError.unexpectedResponse }
        return (data, response)
    }

    /// Anybody on the way can end a connection with a TLS alert of his choice, and URLSession turns that into errors about
    /// certificates. So the code alone never says anything about the server or the login, it only counts together
    /// with what our delegate saw.
    private func meaning(of error: any Error, for request: URLRequest, under rules: RequestRules) -> APIError? {
        let code = (error as? URLError)?.code
        // iOS refuses an untrusted certificate for a public name even after we accepted it.
        if code == .secureConnectionFailed, rules.acceptedPin, !address.allowsFingerprintConfirmation {
            return .certificateRejected
        }
        // A server that insists on a client certificate just hangs up. For a write that stays an open question.
        let hungUp: [URLError.Code] = [
            .networkConnectionLost, .secureConnectionFailed, .clientCertificateRequired, .clientCertificateRejected,
        ]
        if request.httpMethod == "GET", let code, hungUp.contains(code), rules.serverAskedForClientCertificate {
            return .clientCertificateRequired
        }
        return nil
    }
}

extension ServerAddress {
    /// A link with a login in it does not count, URLSession would use that login. Neither does a name with a final
    /// dot: it skips the search domains, so it can lead to another machine than the name the user typed.
    func isOrigin(of url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil,
              let host = parts.encodedHost, !host.hasSuffix("."),
              let other = try? ServerAddress(parsing: "https://\(host):\(parts.port ?? 443)")
        else { return false }
        return other == self
    }
}

enum CertificateVerdict: Equatable {
    case systemTrusted
    case pinned
    case refused(APIError)
}

/// A pinned certificate may be expired or carry another name: the user confirmed exactly this one for exactly this address.
/// While there is a pin, no other certificate passes, also none that the system trusts: many companies can issue one for
/// any name. The system is asked only without a pin, because it may turn to the issuer over the network.
func certificateVerdict(isSystemTrusted: @autoclosure () -> Bool, presented: String?, pinned: String?) -> CertificateVerdict {
    guard let pinned else {
        if isSystemTrusted() { return .systemTrusted }
        return .refused(presented == nil ? .unreachable : .certificateRejected)
    }
    guard let presented else { return .refused(.unreachable) }
    if Fingerprint.normal(presented) == Fingerprint.normal(pinned) { return .pinned }
    return .refused(.certificateChanged(old: Fingerprint.display(pinned), new: Fingerprint.display(presented)))
}

/// One per request, so every request knows its own reason for a refusal.
private final class RequestRules: NSObject, URLSessionTaskDelegate {
    private struct State {
        var refusal: APIError?
        // About the latest connection only. URLSession may open several for one GET.
        var accepted: CertificateVerdict?
        var askedForClientCertificate = false
        var certificatesSeen = 0
        var lastConnectionShowedOne = false
    }

    private let address: ServerAddress
    private let pinnedFingerprint: String?
    private let state = Mutex(State())

    var refusal: APIError? { state.withLock { $0.refusal } }
    var acceptedPin: Bool { state.withLock { $0.accepted == .pinned } }
    /// Only if it was the server we accepted, on the connection that failed.
    var serverAskedForClientCertificate: Bool {
        state.withLock { $0.accepted != nil && $0.askedForClientCertificate && $0.lastConnectionShowedOne }
    }

    init(address: ServerAddress, pinnedFingerprint: String?) {
        self.address = address
        self.pinnedFingerprint = pinnedFingerprint
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let trust = challenge.protectionSpace.serverTrust else {
            return refuseLogin(challenge, completionHandler: completionHandler)
        }

        let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        let verdict = certificateVerdict(
            isSystemTrusted: SecTrustEvaluateWithError(trust, nil),
            presented: leaf.map { Fingerprint.sha256(of: SecCertificateCopyData($0) as Data) },
            pinned: pinnedFingerprint
        )
        state.withLock {
            $0.certificatesSeen += 1
            $0.askedForClientCertificate = false
            if case .refused(let reason) = verdict {
                $0.accepted = nil
                $0.refusal = reason
            } else {
                $0.accepted = verdict
            }
        }
        switch verdict {
        case .systemTrusted:
            completionHandler(.performDefaultHandling, nil)
        case .pinned:
            completionHandler(.useCredential, URLCredential(trust: trust))
        case .refused:
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// Our login is in the request already. Nothing else on the device is offered to a server or proxy.
    private func refuseLogin(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            // Many servers only ask and also work without one.
            state.withLock { $0.askedForClientCertificate = true }
            return completionHandler(.useCredential, nil)
        }
        // Every other answer than cancelling makes URLSession send the request again, also a write.
        let status = (challenge.failureResponse as? HTTPURLResponse)?.statusCode
        state.withLock { $0.refusal = status == 401 ? .unauthorized : .unreachable }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    /// Comes before the task ends. A connection that broke before the server showed anything calls no other method, and
    /// what we know from the one before says nothing about it.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let connections = metrics.transactionMetrics
        state.withLock {
            $0.lastConnectionShowedOne = connections.last?.negotiatedTLSProtocolVersion != nil
                && $0.certificatesSeen >= connections.count
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // A 302 turns a POST into a GET, so ask what the caller sent and not what comes next.
        guard let original = task.originalRequest, original.httpMethod == "GET", request.httpMethod == "GET",
              let url = request.url, address.isOrigin(of: url)
        else {
            state.withLock { $0.refusal = .redirectRefused }
            return completionHandler(nil)
        }
        var next = request
        next.setValue(original.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
        completionHandler(next)
    }
}
