import CryptoKit
import Foundation
import NetBirdKit

enum BrowserLoginError: Error, Equatable {
    /// The user closed the sheet.
    case cancelled
    case timedOut
    /// The app was locked for so long that the login was dropped.
    case lockedTooLong
    /// Other apps use both ports the server knows.
    case portsInUse
    /// The device did not open a port for another reason. The code is the system's number for it.
    case portNotOpened(code: Int32)
    /// There is no login page, or it is not on the server the user entered.
    case notOffered
    /// The login page or the server said no, in its own words.
    case refused(message: String)
    case failed
    case connection(APIError)
}

/// Signs in on the server's own login page. The result is only for creating an access token, it is never stored.
///
/// Never ask for `offline_access` and never send a refresh request: on NetBird 0.86.0 with SQLite one of them blocks
/// every login until the server restarts.
struct BrowserLogin {
    /// The server refuses every other redirect.
    static let ports: [UInt16] = [53000, 54000]
    static let callbackScheme = "de.superuser404.carnelian"
    private static let clientID = "netbird-cli"

    let transport: any HTTPTransport
    let sheet: any LoginSheet
    var ports = Self.ports
    var timeout = Duration.seconds(300)
    /// The login is not used before this returns, and thrown away if the answer is false.
    var untilUnlocked: () async -> Bool = { true }
    var listen: (_ ports: [UInt16], _ state: String) async throws(BrowserLoginError) -> RedirectListener = { @MainActor ports, state throws(BrowserLoginError) in
        try RedirectListener(ports: ports, state: state, scheme: Self.callbackScheme)
    }

    private struct Endpoints {
        let authorization, token: URL
    }

    static func randomText() -> String { text(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })) }

    private static func text(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Throws only if the server could not be asked.
    func isOffered(at address: ServerAddress) async throws(APIError) -> Bool { try await endpoints(of: address) != nil }

    func signIn(address: ServerAddress) async throws(BrowserLoginError) -> Credential {
        let endpoints: Endpoints?
        do throws(APIError) {
            endpoints = try await self.endpoints(of: address)
        } catch {
            throw .connection(error)
        }
        guard let endpoints else { throw .notOffered }

        let (state, verifier) = (Self.randomText(), Self.randomText())
        let listener = try await listen(ports, state)
        defer { listener.close() }
        let redirectURI = "http://localhost:\(listener.port)/"
        guard let page = Self.loginPage(endpoints.authorization, state: state, verifier: verifier, redirectURI: redirectURI) else { throw .notOffered }

        guard try await wait(for: page, listener) == listener.callback else { throw .failed }
        listener.close()
        switch listener.redirect {
        case .code(let code):
            try await waitForUnlock()
            let login = try await exchange(code, verifier, redirectURI, at: endpoints.token, of: address)
            // The lock may have closed again in the meantime.
            try await waitForUnlock()
            return login
        case .refused(let message): throw .refused(message: message)
        case nil: throw .failed
        }
    }

    private func waitForUnlock() async throws(BrowserLoginError) {
        let isInTime = await untilUnlocked()
        guard !Task.isCancelled else { throw .cancelled }
        guard isInTime else { throw .lockedTooLong }
    }

    private func wait(for page: URL, _ listener: RedirectListener) async throws(BrowserLoginError) -> URL {
        let login = Task { () -> Result<URL, LoginSheetError> in
            do throws(LoginSheetError) {
                return .success(try await sheet.open(page, callbackScheme: Self.callbackScheme))
            } catch {
                return .failure(error)
            }
        }
        listener.onLoss = { login.cancel() }
        // Also counts while the app is in the background.
        let clock = Task { () -> Bool in
            guard (try? await Task.sleep(for: timeout)) != nil else { return false }
            login.cancel()
            return true
        }
        let result = await withTaskCancellationHandler {
            await login.value
        } onCancel: {
            login.cancel()
        }
        clock.cancel()
        if case .failure = result, let loss = listener.loss { throw loss }
        switch result {
        case .success(let url): return url
        case .failure(.failed): throw .failed
        case .failure(.dismissed): throw await clock.value ? .timedOut : .cancelled
        }
    }

    private func exchange(
        _ code: String, _ verifier: String, _ redirectURI: String, at url: URL, of address: ServerAddress
    ) async throws(BrowserLoginError) -> Credential {
        let answer: OpenRequests.Answer
        do throws(APIError) {
            answer = try await OpenRequests(address: address, transport: transport).post([
                ("grant_type", "authorization_code"),
                ("client_id", Self.clientID),
                ("code", code),
                ("code_verifier", verifier),
                ("redirect_uri", redirectURI),
            ], to: url)
        } catch {
            throw Task.isCancelled ? .cancelled : .connection(error)
        }
        if 200..<300 ~= answer.status, let token = answer.body?["access_token"]?.text, !token.isEmpty { return .bearer(token) }
        guard let message = answer.body?["error_description"]?.text ?? answer.body?["error"]?.text else { throw .failed }
        throw .refused(message: message)
    }

    private static func loginPage(_ endpoint: URL, state: String, verifier: String, redirectURI: String) -> URL? {
        var page = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        page?.queryItems = [
            ("response_type", "code"),
            ("client_id", clientID),
            ("redirect_uri", redirectURI),
            ("scope", "openid profile email groups"),
            ("state", state),
            ("code_challenge", text(Data(SHA256.hash(data: Data(verifier.utf8))))),
            ("code_challenge_method", "S256"),
        ].map(URLQueryItem.init)
        return page?.url
    }

    private func endpoints(of address: ServerAddress) async throws(APIError) -> Endpoints? {
        let answer: OpenRequests.Answer
        do throws(APIError) {
            answer = try await OpenRequests(address: address, transport: transport).get("/oauth2/.well-known/openid-configuration")
        } catch .redirectRefused {
            return nil
        }
        // A server that names another origin would send the password, or the code, somewhere else.
        guard answer.status == 200,
              Self.url(in: answer.body?["issuer"], on: address) != nil,
              let authorization = Self.url(in: answer.body?["authorization_endpoint"], on: address),
              let token = Self.url(in: answer.body?["token_endpoint"], on: address)
        else { return nil }
        return Endpoints(authorization: authorization, token: token)
    }

    private static func url(in value: JSONValue?, on address: ServerAddress) -> URL? {
        guard let text = value?.text, let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.encodedHost, !host.hasSuffix("."),
              (try? ServerAddress(parsing: "https://\(host):\(parts.port ?? 443)")) == address
        else { return nil }
        return parts.url
    }
}
