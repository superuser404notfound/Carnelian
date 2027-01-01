import CryptoKit
import Foundation
import NetBirdKit
import Network
import Security
import Synchronization
import Testing
import UIKit
@testable import Carnelian

private let discovery = "GET /oauth2/.well-known/openid-configuration"
private let creation = "POST /api/users/user-one/tokens"
private let deletion = "DELETE /api/users/user-one/tokens/token-one"

@Suite(.timeLimit(.minutes(1)))
struct BrowserLoginTests {
    private func login(_ scene: ConnectScene) -> BrowserLogin {
        BrowserLogin(
            transport: scene.server.transport(for: scene.address, pin: nil), sheet: scene.sheet, ports: scene.ports, timeout: scene.timeout
        )
    }

    private func failure(_ scene: ConnectScene) async -> BrowserLoginError? {
        do throws(BrowserLoginError) {
            _ = try await login(scene).signIn(address: scene.address)
            return nil
        } catch {
            return error
        }
    }

    private func offering() throws -> ConnectScene {
        let scene = try ConnectScene()
        scene.server.offerBrowserLogin(at: scene.address.origin)
        return scene
    }

    @Test func usesThePortsAndTheTimeTheServerKnows() {
        #expect(BrowserLogin.ports == [53000, 54000])
        #expect(BrowserLogin(transport: FakeServer().transport(for: try! ServerAddress(parsing: "a"), pin: nil), sheet: FakeSheet()).timeout == .seconds(300))
    }

    @Test func signsInWithACodeAndAProof() async throws {
        let scene = try offering()
        let credential = try await login(scene).signIn(address: scene.address)
        guard case .bearer("the-jwt") = credential else {
            Issue.record("Not the access token")
            return
        }

        let url = try #require(scene.sheet.opened.first)
        #expect(url.absoluteString.hasPrefix("https://nas.local/oauth2/auth?"))
        #expect(url.query("response_type") == "code")
        #expect(url.query("client_id") == "netbird-cli")
        #expect(url.query("redirect_uri") == "http://localhost:\(scene.ports[0])/")
        #expect(url.query("scope") == "openid profile email groups")
        #expect(url.query("code_challenge_method") == "S256")
        #expect(url.query("state").count >= 32)

        let exchange = try #require(scene.server.sent.last)
        #expect(exchange.line == "POST /oauth2/token")
        #expect(exchange.authorization == nil)
        let form = try #require(URL(string: "https://form/?\(exchange.body)"))
        #expect(form.query("grant_type") == "authorization_code")
        #expect(form.query("code") == "the-code")
        #expect(form.query("client_id") == "netbird-cli")
        #expect(form.query("redirect_uri") == "http://localhost:\(scene.ports[0])/")
        let proof = Data(SHA256.hash(data: Data(form.query("code_verifier").utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        #expect(url.query("code_challenge") == proof)
        #expect(await becomesFree(scene.ports[0]))
    }

    @Test func neverAsksForOfflineAccess() async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(scene.sheet.opened.allSatisfy { !$0.absoluteString.contains("offline_access") })
        #expect(!scene.server.sent.isEmpty)
        #expect(scene.server.sent.allSatisfy { !$0.body.contains("refresh_token") && !$0.body.contains("never-use") })
    }

    @Test func everyLoginHasItsOwnSecrets() async throws {
        let scene = try offering()
        _ = try await login(scene).signIn(address: scene.address)
        // Dispatch hands the sockets back in the next turns of the main thread.
        try await Task.sleep(for: .milliseconds(200))
        _ = try await login(scene).signIn(address: scene.address)
        let (first, second) = (scene.sheet.opened[0], scene.sheet.opened[1])
        #expect(first.query("state") != second.query("state"))
        #expect(first.query("code_challenge") != second.query("code_challenge"))
        // The system keeps some closed connections for 30 seconds. They must not keep the port from the next login.
        #expect(second.redirectPort == scene.ports[0])
    }

    @Test func wrongStateIsRefused() async throws {
        let scene = try offering()
        scene.sheet.act = { _, url async throws(LoginSheetError) in
            let answer = await rawRequest("GET /?code=stolen&state=other HTTP/1.1", to: url.redirectPort)
            #expect(answer.hasPrefix("HTTP/1.1 400"))
            #expect(answer.header("Location") == nil)
            throw .dismissed
        }
        #expect(await failure(scene) == .cancelled)
        #expect(!scene.server.lines.contains("POST /oauth2/token"))
    }

    /// Anything on this device can talk to the port. The wait has to survive that.
    @Test func otherRequestsDoNotEndTheWait() async throws {
        let scene = try offering()
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            let port = url.redirectPort
            let good = "code=the-code&state=\(url.query("state"))"
            for (line, headers) in [
                ("GET /favicon.ico HTTP/1.1", nil),
                ("GET /other?\(good) HTTP/1.1", nil),
                ("POST /?\(good) HTTP/1.1", nil),
                ("GET /?code=a&\(good) HTTP/1.1", nil),
                ("GET /?state=\(url.query("state")) HTTP/1.1", nil),
                ("GET /?\(good) HTTP/1.1", "Host: evil.example.com:\(port)\r\n"),
                ("GET /?\(good) HTTP/1.1", "X-Long: \(String(repeating: "a", count: 20000))\r\n"),
                ("nonsense", nil),
            ] {
                let answer = await rawRequest(line, headers: headers, to: port)
                #expect(!answer.contains(" 302 "), "\(line.prefix(30))")
                #expect(answer.header("Location") == nil)
            }
            return try await sheet.follow(url)
        }
        #expect(await failure(scene) == nil)
        #expect(scene.server.sent.last?.body.contains("code=the-code") == true)
    }

    @Test func aSecondRedirectChangesNothing() async throws {
        let scene = try offering()
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            let callback = try await sheet.follow(url)
            let again = await rawRequest("GET /?code=second&state=\(url.query("state")) HTTP/1.1", to: url.redirectPort)
            #expect(!again.contains(" 302 "))
            return callback
        }
        #expect(await failure(scene) == nil)
        #expect(scene.server.sent.last?.body.contains("code=the-code") == true)
    }

    @Test func theWayBackCarriesNeitherCodeNorState() async throws {
        let scene = try offering()
        var callbacks: [String] = []
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            let callback = try await sheet.follow(url)
            callbacks.append(callback.absoluteString)
            #expect(!callback.absoluteString.contains("the-code"))
            #expect(!callback.absoluteString.contains(url.query("state")))
            return callback
        }
        _ = await failure(scene)
        _ = await failure(scene)
        #expect(callbacks.allSatisfy { $0.hasPrefix("de.superuser404.carnelian:") })
        #expect(Set(callbacks).count == 2)
    }

    @Test func aWayBackThatIsNotOursIsRefused() async throws {
        let scene = try offering()
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            _ = try await sheet.follow(url)
            return URL(string: "de.superuser404.carnelian:/signed-in?id=guessed")!
        }
        #expect(await failure(scene) == .failed)
        #expect(!scene.server.lines.contains("POST /oauth2/token"))
    }

    @Test func dismissingTheSheetFreesThePort() async throws {
        let scene = try offering()
        scene.sheet.act = { _, url async throws(LoginSheetError) in
            #expect(await !isFree(url.redirectPort))
            throw .dismissed
        }
        #expect(await failure(scene) == .cancelled)
        #expect(await becomesFree(scene.ports[0]))
    }

    @Test func leavingClosesTheSheetAndFreesThePort() async throws {
        let scene = try offering()
        scene.sheet.act = { _, _ async throws(LoginSheetError) in try await FakeSheet.waitForDismissal() }
        let model = await scene.connectToBrowserStep()
        let login = Task { await model.signInWithBrowser() }
        await wait { !scene.sheet.opened.isEmpty }
        model.leave()
        await login.value
        #expect(await becomesFree(scene.ports[0]))
        #expect(scene.saved == nil)
        #expect(!scene.server.lines.contains("POST /oauth2/token"))
    }

    @Test func theSecondPortIsTheFallback() async throws {
        let scene = try offering()
        let other = try await occupy(scene.ports[0])
        #expect(await failure(scene) == nil)
        #expect(scene.sheet.opened.first?.redirectPort == scene.ports[1])

        let both = try await occupy(scene.ports[1])
        #expect(await failure(scene) == .portsInUse)
        #expect(scene.sheet.opened.count == 1)
        other.cancel()
        both.cancel()
    }

    /// `localhost` can also mean ::1, and another app there would get the code.
    @Test func bothLoopbackAddressesAreOurs() async throws {
        let scene = try offering()
        scene.sheet.act = { _, url async throws(LoginSheetError) in
            let line = "GET /?code=the-code&state=\(url.query("state")) HTTP/1.1"
            guard let location = await rawRequest(line, to: url.redirectPort, at: "::1").header("Location") else { throw .failed }
            return URL(string: location)!
        }
        #expect(await failure(scene) == nil)
        #expect(await becomesFree(scene.ports[0]))
    }

    @Test func aPortTakenOnTheOtherAddressIsTaken() async throws {
        let scene = try offering()
        let other = try await occupy(scene.ports[0], at: .ipv6(.loopback))
        #expect(await failure(scene) == nil)
        #expect(scene.sheet.opened.first?.redirectPort == scene.ports[1])
        #expect(await isFree(scene.ports[0]))
        other.cancel()
    }

    /// The system would hand out the single address as well if the login allowed it.
    @Test(arguments: [Holder.allIPv4, .allIPv6, .both]) func aPortHeldOnAllAddressesIsTaken(_ holder: Holder) async throws {
        let scene = try offering()
        let others = try scene.ports.map { try hold($0, on: holder) }
        defer { others.forEach { close($0) } }
        #expect(await failure(scene) == .portsInUse)
        #expect(scene.sheet.opened.isEmpty)
    }

    // MARK: Ports that do not open

    private func words(_ error: BrowserLoginError) -> String {
        let problem = ConnectProblemText(.browser(error), place: .browser(.you, isElsewhere: false))
        return [problem.title, problem.advice].compactMap { $0 }.map { text($0) }.joined(separator: " ")
    }

    /// Only root gets the ports below 1024, so this is a real error of the system.
    @Test func anotherErrorDoesNotBlameAnotherApp() async throws {
        let scene = try offering()
        var browser = login(scene)
        browser.ports = [1, 2]
        await #expect(throws: BrowserLoginError.portNotOpened(code: EACCES)) { try await browser.signIn(address: scene.address) }
        #expect(scene.sheet.opened.isEmpty)

        let words = words(.portNotOpened(code: EACCES))
        #expect(words.contains("error 13"))
        #expect(!words.contains("nother app"))
        #expect(self.words(.portsInUse).contains("Another app uses the ports"))
    }

    @Test func oneTakenPortDoesNotExplainTheOther() async throws {
        let scene = try offering()
        let other = try await occupy(scene.ports[0])
        defer { other.cancel() }
        for ports in [[scene.ports[0], 1], [1, scene.ports[0]]] {
            var browser = login(scene)
            browser.ports = ports
            await #expect(throws: BrowserLoginError.portNotOpened(code: EACCES)) { try await browser.signIn(address: scene.address) }
        }
        var browser = login(scene)
        browser.ports = [1, scene.ports[1]]
        _ = try await browser.signIn(address: scene.address)
        #expect(scene.sheet.opened.map(\.redirectPort) == [scene.ports[1]])
    }

    @Test func aDeviceWithoutIPv6CanSignIn() async throws {
        let scene = try offering()
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            if family == .v6 { throw LoopbackSocket.Failure(code: EADDRNOTAVAIL) }
            return try .listening(on: port, family)
        }) { listener, sheet, url async throws(LoginSheetError) in
            #expect(listener.sockets.count == 1)
            return try await sheet.follow(url)
        }
        #expect(result == nil)
    }

    @Test func aDeviceWithoutIPv4Cannot() async throws {
        let scene = try offering()
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            if family == .v4 { throw LoopbackSocket.Failure(code: EADDRNOTAVAIL) }
            return try .listening(on: port, family)
        }) { _, sheet, url async throws(LoginSheetError) in try await sheet.follow(url) }
        #expect(result == .portNotOpened(code: EADDRNOTAVAIL))
        #expect(await becomesFree(scene.ports[0]))
    }

    @Test func aListenerThatNobodyKeepsFreesThePort() async throws {
        let ports = testPorts()
        var listener: RedirectListener? = try RedirectListener(ports: ports, state: "state", scheme: "scheme")
        #expect(listener?.port == ports[0])
        #expect(await !isFree(ports[0]))
        listener = nil
        #expect(await becomesFree(ports[0]))
    }

    /// The system gives the number of a closed socket to the next one.
    @Test func closingTwiceLeavesTheNextSocketAlone() async throws {
        let ports = testPorts()
        let first = try LoopbackSocket.listening(on: ports[0], .v4)
        first.close()
        let second = try LoopbackSocket.listening(on: ports[1], .v4)
        first.close()
        #expect(try first.accept() == nil)
        #expect(throws: LoopbackSocket.Failure(code: EADDRINUSE)) { try LoopbackSocket.listening(on: ports[1], .v4) }
        second.close()
    }

    /// Writing to a closed connection would end the whole app.
    @Test func whoeverHangsUpAtOnceDoesNoHarm() async throws {
        let scene = try offering()
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            for _ in 0..<30 {
                let client = try? LoopbackSocket.connecting(to: url.redirectPort, .v4)
                if let client { await send("GET /none HTTP/1.1\r\n\r\n", on: client) }
                client?.close()
            }
            return try await sheet.follow(url)
        }
        #expect(await failure(scene) == nil)
    }

    @Test func silentConnectionsDoNotBlockTheRedirect() async throws {
        let scene = try offering()
        var silent: [NWConnection] = []
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            for _ in 0..<12 { silent.append(await silentConnection(to: url.redirectPort)) }
            return try await sheet.follow(url)
        }
        #expect(await failure(scene) == nil)
        silent.forEach { $0.cancel() }
    }

    /// Somebody asks for nonsense all the time, and the browser has connected but not spoken yet.
    @Test func answeredConnectionsGoBeforeTheBrowser() async throws {
        let scene = try offering()
        scene.sheet.act = { _, url async throws(LoginSheetError) in
            let port = url.redirectPort
            @MainActor func answer(_ socket: LoopbackSocket) async -> String {
                for _ in 0..<200 {
                    guard let data = try? socket.receive(atMost: 1000) else {
                        try? await Task.sleep(for: .milliseconds(5))
                        continue
                    }
                    return String(decoding: data, as: UTF8.self)
                }
                return ""
            }
            do {
                var others: [LoopbackSocket] = []
                for _ in 0..<8 {
                    let other = try LoopbackSocket.connecting(to: port, .v4)
                    others.append(other)
                    await send("GET /none HTTP/1.1\r\nHost: localhost:\(port)\r\n\r\n", on: other)
                }
                for other in others {
                    let text = await answer(other)
                    #expect(text.contains(" 404 "), "\(text)")
                }
                let browser = try LoopbackSocket.connecting(to: port, .v4)
                try await Task.sleep(for: .milliseconds(50))
                others.append(try .connecting(to: port, .v4))
                try await Task.sleep(for: .milliseconds(50))
                await send("GET /?code=the-code&state=\(url.query("state")) HTTP/1.1\r\nHost: localhost:\(port)\r\n\r\n", on: browser)
                guard let location = await answer(browser).header("Location") else { throw LoginSheetError.failed }
                return URL(string: location)!
            } catch {
                throw .failed
            }
        }
        #expect(await failure(scene) == nil)
    }

    // MARK: Return to the app

    /// A login whose sheet can reach the listener. Closing the sockets stands for what iOS does to a suspended app.
    private func returning(
        _ scene: ConnectScene, open: @escaping RedirectListener.Opener = { port, family throws(LoopbackSocket.Failure) in
            try .listening(on: port, family)
        }, _ act: @escaping (RedirectListener, FakeSheet, URL) async throws(LoginSheetError) -> URL
    ) async -> BrowserLoginError? {
        var browser = login(scene)
        var listener: RedirectListener?
        browser.listen = { @MainActor ports, state throws(BrowserLoginError) in
            let new = try RedirectListener(ports: ports, state: state, scheme: BrowserLogin.callbackScheme, open: open)
            listener = new
            return new
        }
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            guard let listener else { throw .failed }
            return try await act(listener, sheet, url)
        }
        do throws(BrowserLoginError) {
            _ = try await browser.signIn(address: scene.address)
            return nil
        } catch {
            return error
        }
    }

    private func comeBack() { NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil) }

    @Test func aWorkingListenerStaysAfterTheReturn() async throws {
        let scene = try offering()
        let result = await returning(scene) { listener, sheet, url async throws(LoginSheetError) in
            let before = listener.sockets.map(ObjectIdentifier.init)
            #expect(!before.isEmpty)
            comeBack()
            try? await Task.sleep(for: .milliseconds(500))
            #expect(listener.sockets.map(ObjectIdentifier.init) == before)
            return try await sheet.follow(url)
        }
        #expect(result == nil)
    }

    @Test func aLostPortIsOpenedAgain() async throws {
        let scene = try offering()
        let result = await returning(scene) { listener, sheet, url async throws(LoginSheetError) in
            for socket in listener.sockets { socket.close() }
            comeBack()
            var callback: URL?
            for _ in 0..<40 where callback == nil {
                try? await Task.sleep(for: .milliseconds(100))
                callback = try? await sheet.follow(url)
            }
            guard let callback else { throw .failed }
            return callback
        }
        #expect(result == nil)
    }

    private func follow(_ url: URL, _ sheet: FakeSheet) async throws(LoginSheetError) -> URL {
        for _ in 0..<40 {
            if let callback = try? await sheet.follow(url) { return callback }
            try? await Task.sleep(for: .milliseconds(100))
        }
        throw .failed
    }

    /// The socket here is a connection, and nobody can accept on one. It says so once its other side hangs up, which is
    /// together with the check after the return. Both want the port open again, and it is opened once.
    @Test func aListenerThatBreaksIsOpenedAgainOnce() async throws {
        let scene = try offering()
        let other = try LoopbackSocket.listening(on: scene.ports[1], .v4)
        var opened = 0
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            if family == .v4 { opened += 1 }
            if family == .v4, opened == 1 { return try .connecting(to: scene.ports[1], .v4) }
            return try .listening(on: port, family)
        }) { _, sheet, url async throws(LoginSheetError) in
            var end: LoopbackSocket?
            for _ in 0..<50 where end == nil {
                end = try? other.accept()
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(end != nil)
            end?.close()
            comeBack()
            return try await self.follow(url, sheet)
        }
        #expect(result == nil)
        #expect(opened == 2)
        other.close()
    }

    /// The same without a return to the app.
    @Test func aListenerThatBreaksByItselfIsOpenedAgain() async throws {
        let scene = try offering()
        let other = try LoopbackSocket.listening(on: scene.ports[1], .v4)
        other.onEvent { (try? other.accept())?.close() }
        var opened = 0
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            if family == .v4 { opened += 1 }
            if family == .v4, opened == 1 { return try .connecting(to: scene.ports[1], .v4) }
            return try .listening(on: port, family)
        }) { _, sheet, url async throws(LoginSheetError) in try await self.follow(url, sheet) }
        #expect(result == nil)
        other.close()
    }

    /// Every new one breaks too, as soon as it is there.
    @Test func aListenerThatKeepsBreakingEndsTheLogin() async throws {
        let scene = try offering()
        let other = try LoopbackSocket.listening(on: scene.ports[1], .v4)
        other.onEvent { (try? other.accept())?.close() }
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            try family == .v4 ? .connecting(to: scene.ports[1], .v4) : .listening(on: port, family)
        }) { _, _, _ async throws(LoginSheetError) in
            try? await Task.sleep(for: .seconds(5))
            throw .dismissed
        }
        #expect(result == .portNotOpened(code: EINVAL))
        other.close()
    }

    /// The check after the return cannot succeed: its port belongs to a socket that never answers, and the listener has
    /// another one. The redirect comes while the check still waits.
    @Test func theRedirectDuringTheCheckIsNotCutOff() async throws {
        let scene = try offering()
        let silent = try LoopbackSocket.listening(on: scene.ports[0], .v4)
        var opened = 0
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            if family == .v4 { opened += 1 }
            return try .listening(on: family == .v4 ? scene.ports[1] : port, family)
        }) { listener, _, url async throws(LoginSheetError) in
            comeBack()
            try? await Task.sleep(for: .milliseconds(200))
            guard let browser = try? LoopbackSocket.connecting(to: scene.ports[1], .v4) else { throw .failed }
            await send("GET /?code=the-code&state=\(url.query("state")) HTTP/1.1\r\nHost: localhost:\(url.redirectPort)\r\n\r\n", on: browser)
            try? await Task.sleep(for: .seconds(3))
            #expect(listener.redirect == .code("the-code"))
            return listener.callback
        }
        #expect(result == nil)
        #expect(opened == 1)
        silent.close()
    }

    /// A connection from before shares the port with the lost socket.
    @Test func anOpenConnectionDoesNotKeepTheLostPort() async throws {
        let scene = try offering()
        var silent: [NWConnection] = []
        let result = await returning(scene) { listener, sheet, url async throws(LoginSheetError) in
            for host in ["127.0.0.1", "::1"] as [NWEndpoint.Host] { silent.append(await silentConnection(to: url.redirectPort, at: host)) }
            try? await Task.sleep(for: .milliseconds(200))
            for socket in listener.sockets { socket.close() }
            comeBack()
            return try await self.follow(url, sheet)
        }
        #expect(result == nil)
        silent.forEach { $0.cancel() }
    }

    /// Otherwise the user types his password and lands on the page of another app.
    @Test func aPortTakenDuringTheTripEndsTheLogin() async throws {
        let scene = try offering()
        var other: NWListener?
        let start = ContinuousClock.now
        let result = await returning(scene) { listener, _, url async throws(LoginSheetError) in
            for socket in listener.sockets { socket.close() }
            other = try? await occupy(url.redirectPort)
            #expect(other != nil)
            comeBack()
            return try await FakeSheet.waitForDismissal()
        }
        #expect(result == .portsInUse)
        #expect(scene.sheet.isDone)
        #expect(start.duration(to: .now) < .seconds(10))
        #expect(!scene.server.lines.contains("POST /oauth2/token"))
        other?.cancel()
    }

    @Test func aPortThatDoesNotOpenAgainIsNotCalledTaken() async throws {
        let scene = try offering()
        var isBroken = false
        let result = await returning(scene, open: { port, family throws(LoopbackSocket.Failure) in
            if isBroken { throw LoopbackSocket.Failure(code: EMFILE) }
            return try .listening(on: port, family)
        }) { listener, _, _ async throws(LoginSheetError) in
            isBroken = true
            for socket in listener.sockets { socket.close() }
            comeBack()
            return try await FakeSheet.waitForDismissal()
        }
        #expect(result == .portNotOpened(code: EMFILE))
    }

    @Test func theWaitHasAnEnd() async throws {
        let scene = try offering()
        scene.timeout = .milliseconds(100)
        scene.sheet.act = { _, _ async throws(LoginSheetError) in try await FakeSheet.waitForDismissal() }
        #expect(await failure(scene) == .timedOut)
        #expect(await becomesFree(scene.ports[0]))
    }

    @Test func theLoginPageMayRefuse() async throws {
        let scene = try offering()
        scene.sheet.act = { _, url async throws(LoginSheetError) in
            let line = "GET /?error=access_denied&error_description=not%20**today**&state=\(url.query("state")) HTTP/1.1"
            guard let location = await rawRequest(line, to: url.redirectPort).header("Location") else { throw .failed }
            return URL(string: location)!
        }
        #expect(await failure(scene) == .refused(message: "not **today**"))
        #expect(!scene.server.lines.contains("POST /oauth2/token"))
    }

    @Test func aRefusedCodeShowsTheServersWords() async throws {
        let scene = try offering()
        scene.server.answer("POST /oauth2/token", 400, #"{"error":"invalid_grant","error_description":"code expired"}"#)
        #expect(await failure(scene) == .refused(message: "code expired"))
    }

    @Test func endpointsMustBeOnTheServer() async throws {
        for (key, bad) in [
            ("authorization_endpoint", "https://evil.example.com/oauth2/auth"),
            ("authorization_endpoint", "http://nas.local/oauth2/auth"),
            ("authorization_endpoint", "https://nas.local:8443/oauth2/auth"),
            ("authorization_endpoint", "https://nas.local@evil.example.com/oauth2/auth"),
            ("token_endpoint", "https://evil.example.com/oauth2/token"),
            ("issuer", "https://evil.example.com/oauth2"),
        ] {
            let scene = try offering()
            var fields = [
                "issuer": "https://nas.local/oauth2",
                "authorization_endpoint": "https://nas.local/oauth2/auth",
                "token_endpoint": "https://nas.local/oauth2/token",
            ]
            fields[key] = bad
            scene.server.answer(discovery, 200, String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
            #expect(await failure(scene) == .notOffered, "\(bad)")
            #expect(scene.sheet.opened.isEmpty)
            let model = scene.connect()
            await model.checkAddress()
            #expect(model.step == .method(browserAvailable: false))
        }
    }

    // MARK: Own token

    @Test func browserLoginEndsInAnOwnToken() async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        await model.signInWithBrowser()
        #expect(model.step == .done)

        let sent = scene.server.sent.drop { $0.line != "POST /oauth2/token" }.dropFirst()
        // Nothing is open yet, the first server waits for the unlock.
        #expect(sent.map(\.line) == ["GET /api/users/current", creation, "GET /api/users/current"])
        #expect(sent.map(\.authorization) == ["Bearer the-jwt", "Bearer the-jwt", "Token nbp_own"])
        let body = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(sent.dropFirst().first).body.utf8))
        guard case .string(let name) = body["name"] else {
            Issue.record("No name")
            return
        }
        #expect(name.wholeMatch(of: /Carnelian [a-z0-9]{6}/) != nil)
        #expect(body["expires_in"] == .int(90))

        let saved = try #require(scene.saved)
        #expect(saved.secret == "nbp_own")
        #expect(saved.tokenID == "token-one")
        #expect(saved.expiresAt != nil)
        for item in scene.app.keychain.items {
            let data = item[kSecValueData as String] as? Data ?? Data()
            #expect(!String(decoding: data, as: UTF8.self).contains("jwt"))
        }
    }

    @Test(arguments: [0, 366, -1, nil]) func daysOutOfRangeSendNothing(_ days: Int?) async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        let before = scene.server.sent.count
        model.days = days
        await model.signInWithBrowser()
        #expect(model.problem == .token(.daysOutOfRange))
        #expect(scene.sheet.opened.isEmpty)
        #expect(scene.server.sent.count == before)

        let issuer = TokenIssuer(transport: scene.server.transport(for: scene.address, pin: nil))
        await #expect(throws: TokenIssueError.daysOutOfRange) {
            try await issuer.createToken(with: .bearer("jwt"), days: days ?? 0, address: scene.address)
        }
        #expect(scene.server.sent.count == before)
    }

    @Test(arguments: [1, 365]) func theLimitsThemselvesAreFine(_ days: Int) async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        model.days = days
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(scene.server.sent.first { $0.line == creation }?.body.contains("\"expires_in\":\(days)") == true)
    }

    @Test func refusedTokenStoresNothing() async throws {
        let scene = try offering()
        scene.server.answer(creation, 403)
        let model = await scene.connectToBrowserStep()
        scene.server.answer(creation, 403)
        await model.signInWithBrowser()
        #expect(model.step == .token)
        #expect(model.problem == .token(.refused(.forbidden)))
        #expect(scene.app.credentials.saveCount == 0)
        #expect(scene.app.list.servers.isEmpty)
    }

    @Test func lostAnswerIsNotRetried() async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        scene.server.fail(creation, URLError(.timedOut))
        await model.signInWithBrowser()
        let requests = scene.server.sent.filter { $0.line == creation }
        #expect(requests.count == 1)
        guard case .token(.mayExist(let name)) = model.problem else {
            Issue.record("Nobody hears of the token: \(String(describing: model.problem))")
            return
        }
        #expect(name.hasPrefix("Carnelian "))
        #expect(requests.first?.body.contains(name) == true)
        #expect(scene.saved == nil)
    }

    @Test func anUnreadableAnswerLeavesATokenBehind() async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        scene.server.answer(creation, 200, "{}")
        await model.signInWithBrowser()
        guard case .token(.mayExist) = model.problem else {
            Issue.record("Nobody hears of the token")
            return
        }
    }

    /// The browser login has just worked, the new token has not.
    @Test func aTokenThatDoesNotWorkIsDeletedWithTheBrowserLogin() async throws {
        let scene = try offering()
        let issuer = TokenIssuer(transport: Faulty(server: scene.server, address: scene.address) { $0.isOwn })
        await #expect(throws: TokenIssueError.refused(.unreachable)) {
            try await issuer.createToken(with: .bearer("the-jwt"), days: 90, address: scene.address)
        }
        #expect(scene.server.sent.last?.line == deletion)
        #expect(scene.server.sent.last?.authorization == "Bearer the-jwt")
        #expect(scene.server.lines.filter { $0 == deletion }.count == 1)
    }

    @Test func theNewTokenIsTheSecondTryToDeleteIt() async throws {
        let scene = try offering()
        let looks = Mutex(0)
        let issuer = TokenIssuer(transport: Faulty(server: scene.server, address: scene.address) { request in
            if request.httpMethod == "DELETE" { return !request.isOwn }
            // Fails the check only.
            return request.isOwn && looks.withLock { $0 += 1; return $0 == 1 }
        })
        await #expect(throws: TokenIssueError.refused(.unreachable)) {
            try await issuer.createToken(with: .bearer("the-jwt"), days: 90, address: scene.address)
        }
        #expect(scene.server.sent.last?.line == deletion)
        #expect(scene.server.sent.last?.authorization == "Token nbp_own")
    }

    /// The server deleted it, only the answer got lost.
    @Test func aDeletionWithoutAnAnswerIsCheckedByTheSecondTry() async throws {
        let scene = try offering()
        let isGone = Mutex(false)
        let server = scene.server
        let issuer = TokenIssuer(transport: Faulty(server: server, address: scene.address) { request in
            if request.httpMethod == "DELETE" {
                server.revoke("nbp_own")
                isGone.withLock { $0 = true }
                return true
            }
            // Fails the check only.
            return request.isOwn && !isGone.withLock { $0 }
        })
        await #expect(throws: TokenIssueError.refused(.unreachable)) {
            try await issuer.createToken(with: .bearer("the-jwt"), days: 90, address: scene.address)
        }
    }

    /// Then the refusal says nothing about the deletion.
    @Test func aTokenThatWasNeverAcceptedMayRemain() async throws {
        let scene = try offering()
        scene.server.revoke("nbp_own")
        let issuer = TokenIssuer(transport: Faulty(server: scene.server, address: scene.address) { $0.httpMethod == "DELETE" })
        await #expect(throws: TokenIssueError.leftBehind(name: issuer.name)) {
            try await issuer.createToken(with: .bearer("the-jwt"), days: 90, address: scene.address)
        }
    }

    @Test func aTokenThatNobodyCanDeleteIsNamed() async throws {
        let scene = try offering()
        let issuer = TokenIssuer(transport: Faulty(server: scene.server, address: scene.address) { $0.isOwn || $0.httpMethod == "DELETE" })
        await #expect(throws: TokenIssueError.leftBehind(name: issuer.name)) {
            try await issuer.createToken(with: .bearer("the-jwt"), days: 90, address: scene.address)
        }
    }

    @Test func aTokenThatCannotBeSavedIsDeleted() async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        scene.breakServerList()
        await model.signInWithBrowser()
        #expect(model.problem == .notSaved(leftover: nil))
        #expect(scene.saved == nil)
        #expect(scene.server.sent.last?.line == "DELETE /api/users/user-one/tokens/token-one")
        #expect(scene.server.sent.last?.authorization == "Token nbp_own")
    }

    @Test func ifItCannotBeDeletedTheUserIsTold() async throws {
        let scene = try offering()
        let model = await scene.connectToBrowserStep()
        scene.server.fail("DELETE /api/users/user-one/tokens/token-one", URLError(.timedOut))
        scene.app.credentials.failSaves(.failed(errSecIO))
        await model.signInWithBrowser()
        guard case .notSaved(let name?) = model.problem else {
            Issue.record("Nobody hears of the token")
            return
        }
        #expect(name.hasPrefix("Carnelian "))
    }

    @Test func onlyOwnTokensAreDeleted() async throws {
        let scene = try offering()
        let issuer = TokenIssuer(transport: scene.server.transport(for: scene.address, pin: nil))
        try await issuer.deleteOwnToken(StoredLogin(secret: "nbp_pasted", tokenID: nil, expiresAt: nil), address: scene.address)
        #expect(scene.server.sent.isEmpty)
        try await issuer.deleteOwnToken(StoredLogin(secret: "nbp_own", tokenID: "token-one", expiresAt: nil), address: scene.address)
        #expect(scene.server.lines == ["GET /api/users/current", "DELETE /api/users/user-one/tokens/token-one"])
    }

    // MARK: Lock

    @Test func aLockDuringTheLoginOnlyDelaysIt() async throws {
        let home = try server("home")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        let gate = Gate()
        gate.close()
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            await gate.pass()
            return try await sheet.follow(url)
        }
        let model = await scene.connectToBrowserStep()
        let login = Task { await model.signInWithBrowser() }
        await gate.waitForArrival()

        scene.app.goAway(for: .seconds(120))
        #expect(scene.app.model.phase.text == "locked")
        #expect(model.isWorking)
        gate.open()
        await wait { scene.sheet.isDone }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!scene.server.lines.contains("POST /oauth2/token"))
        #expect(scene.saved == nil)

        await scene.app.model.unlock()
        await login.value
        #expect(model.step == .done)
        #expect(scene.saved?.secret == "nbp_own")
        #expect(scene.app.model.phase.text == "ready nas.local user-one")
    }

    @Test func aLockDuringTheExchangeDelaysTheToken() async throws {
        let home = try server("home")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToBrowserStep()
        let gate = Gate()
        gate.close()
        scene.server.hold("POST /oauth2/token", at: gate)
        let login = Task { await model.signInWithBrowser() }
        await gate.waitForArrival()
        scene.app.goAway(for: .seconds(120))
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!scene.server.lines.contains(creation))
        #expect(model.isWorking)

        await scene.app.model.unlock()
        await login.value
        #expect(model.step == .done)
        #expect(scene.server.lines.contains(creation))
    }

    /// The answer of the browser cannot be used twice, so it is no use to wait longer.
    @Test func aLongLockDropsTheWaitingLogin() async throws {
        let home = try server("home")
        let scene = try ConnectScene(servers: [home])
        scene.lockLimit = .milliseconds(300)
        await scene.app.model.unlock()
        let model = await scene.connectToBrowserStep()
        let gate = Gate()
        gate.close()
        scene.server.hold("POST /oauth2/token", at: gate)
        let login = Task { await model.signInWithBrowser() }
        await gate.waitForArrival()
        scene.app.model.lock()
        gate.open()
        await wait { !model.isWorking }
        #expect(scene.app.model.phase.text == "locked")
        #expect(model.problem == .browser(.lockedTooLong))
        #expect(model.step == .browser)

        await scene.app.model.unlock()
        await login.value
        #expect(!scene.server.lines.contains(creation))
        #expect(scene.saved == nil)
    }

    @Test func theLimitCountsFromTheLatestLock() async throws {
        let home = try server("home")
        let scene = try ConnectScene(servers: [home])
        // Real time, and a busy Mac needs a moment between the second lock and its unlocking.
        scene.lockLimit = .seconds(4)
        await scene.app.model.unlock()
        let gate = Gate()
        gate.close()
        scene.sheet.act = { sheet, url async throws(LoginSheetError) in
            await gate.pass()
            return try await sheet.follow(url)
        }
        let model = await scene.connectToBrowserStep()
        let login = Task { await model.signInWithBrowser() }
        await gate.waitForArrival()
        scene.app.model.lock()
        try await Task.sleep(for: .milliseconds(4200))
        await scene.app.model.unlock()
        scene.app.model.lock()
        gate.open()
        await wait { scene.sheet.isDone }
        await scene.app.model.unlock()
        await login.value
        #expect(model.step == .done)
    }

    // MARK: The token before

    private let userWithTokens = userWithAllRights.replacing(#""peers":{"#, with: #""pats":{"create":true,"read":true,"delete":true},"peers":{"#)

    private let earlier = StoredLogin(secret: "nbp_earlier", tokenID: "token-old", expiresAt: nil)
    private let oldDeletion = "DELETE /api/users/user-one/tokens/token-old"

    private func signedIn(with login: StoredLogin) async throws -> (ConnectScene, ServerRecord) {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(servers: [home])
        scene.app.credentials.put(login, for: scene.address)
        await scene.app.model.unlock()
        return (scene, home)
    }

    @Test func signingInAgainDeletesTheOldOwnToken() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.server.answer(oldDeletion)
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(scene.saved?.secret == "nbp_own")
        #expect(!model.oldTokenMayRemain)
        let deletions = scene.server.sent.filter { $0.line.hasPrefix("DELETE") }
        #expect(deletions.map(\.line) == [oldDeletion])
        #expect(deletions.map(\.authorization) == ["Token nbp_own"])
    }

    @Test func anOldTokenThatStaysIsMentioned() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.server.fail(oldDeletion, URLError(.timedOut))
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(model.oldTokenMayRemain)
        #expect(scene.saved?.secret == "nbp_own")
        #expect(scene.server.lines.filter { $0 == oldDeletion }.count == 1)
    }

    /// "Not found" can also mean that it belongs to somebody else, and the look at it got no real answer.
    @Test func aForgedRequestForACertificateDoesNotHideTheOldToken() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.server.answer(oldDeletion, 404)
        scene.server.fail("GET /api/users/current", APIError.clientCertificateRequired, after: oldDeletion)
        let model = await scene.connectToBrowserStep(to: home)
        scene.app.transport.gate.close()
        let login = Task { await model.signInWithBrowser() }
        await wait { scene.server.lines.contains(oldDeletion) && model.oldTokenMayRemain }
        #expect(model.oldTokenMayRemain)
        scene.app.transport.gate.open()
        await login.value
    }

    @Test func theOldTokenDoesNotHoldUpTheNewLogin() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        let gate = Gate()
        gate.close()
        scene.server.answer(oldDeletion, 500)
        scene.server.hold(oldDeletion, at: gate)
        let model = await scene.connectToBrowserStep(to: home)
        let login = Task { await model.signInWithBrowser() }
        await gate.waitForArrival()
        #expect(model.step == .done)
        await wait { scene.app.model.phase.text == "ready home user-one" }
        #expect(!model.oldTokenMayRemain)
        // Closing the page now loses nothing.
        #expect(scene.app.model.mayHaveOldToken(at: scene.address))
        gate.open()
        await login.value
        #expect(model.oldTokenMayRemain)
        #expect(scene.app.model.mayHaveOldToken(at: scene.address))
    }

    @Test func aSlowConnectionDoesNotHoldUpTheCleanUp() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.server.answer(oldDeletion)
        let model = await scene.connectToBrowserStep(to: home)
        scene.app.transport.gate.close()
        let login = Task { await model.signInWithBrowser() }
        await wait { scene.server.lines.contains(oldDeletion) }
        #expect(scene.app.model.phase.text == "connecting home")
        await wait { !scene.app.model.mayHaveOldToken(at: scene.address) }
        scene.app.transport.gate.open()
        await login.value
        #expect(scene.app.model.phase.text == "ready home user-one")
    }

    /// The one from before is still there, whatever happens to the next.
    @Test func aCleanUpThatWorksKeepsAnEarlierNote() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.app.model.noteOldToken(true, at: scene.address)
        scene.server.answer(oldDeletion)
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(!model.oldTokenMayRemain)
        #expect(scene.app.model.mayHaveOldToken(at: scene.address))
    }

    /// Nobody knows whether the app made it, so nobody can delete it.
    @Test func anOldLoginThatCannotBeReadIsMentioned() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.app.credentials.fail(.failed(errSecIO))
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(model.oldTokenMayRemain)
        #expect(!scene.server.lines.contains { $0.hasPrefix("DELETE") })
    }

    /// The server says "not found" for a revoked token and for one of another user. Only the second still works.
    @Test(arguments: [true, false]) func aMissingOldTokenIsMentionedOnlyIfItWorks(_ works: Bool) async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.server.answer(oldDeletion, 404)
        if !works { scene.server.revoke("nbp_earlier") }
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(model.oldTokenMayRemain == works)
    }

    /// NetBird lets nobody at the tokens of other people, so the own page is the wrong place for it.
    @Test func anOldTokenOfAnotherUserIsNotOnTheOwnPage() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.app.transport.answer(200, userWithTokens)
        scene.server.answer(oldDeletion, 404)
        // Whoever has the old token, it is not the one who has just signed in.
        scene.server.answer("GET /api/users/current", 200, #"{"id":"user-before"}"#, onceSent: oldDeletion)
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(model.oldTokenMayRemain)
        let words = text(ConnectView.oldTokenNotice(model.oldTokenPlace))
        #expect(!words.contains("your own page"))
        #expect(words.contains("It belongs to another user than the one Carnelian is signed in with. That user can delete it in the NetBird dashboard."))
        // The settings do not know whose it was.
        #expect(text(ServerSettingsModel(app: scene.app.model, tools: scene.tools, server: home).oldTokenPlace.text).hasPrefix("If it belongs to the user you are signed in with"))
    }

    /// Without an answer to the deletion nobody knows whose it is.
    @Test func anOldTokenOfAnUnknownUserNamesBothPlaces() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.app.transport.answer(200, userWithTokens)
        scene.server.fail(oldDeletion, URLError(.timedOut))
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.oldTokenMayRemain)
        #expect(text(model.oldTokenPlace.text) == "If it belongs to the user you are signed in with, you find it in Carnelian under Users, on your own page. Otherwise the user it belongs to can delete it in the NetBird dashboard, if the role of that user allows it.")
        scene.app.model.lock()
        #expect(text(model.oldTokenPlace.text) == "The user it belongs to can delete it in the NetBird dashboard, if the role of that user allows it.")
    }

    /// The new token belongs to whoever signed in with the browser, not to the user of the open session.
    @Test(arguments: [true, false]) func aLostTokenIsWhereItsUserFindsIt(_ isSameUser: Bool) async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.app.transport.answer(200, userWithTokens)
        scene.app.model.lock()
        await scene.app.model.unlock()
        let model = await scene.connectToBrowserStep(to: home)
        let user = isSameUser ? "user-one" : "user-two"
        scene.server.answer("GET /api/users/current", 200, #"{"id":"\#(user)"}"#)
        scene.server.fail("POST /api/users/\(user)/tokens", URLError(.timedOut))
        await model.signInWithBrowser()
        guard case .token(.mayExist)? = model.problem else { throw APIError.unexpectedResponse }
        let words = text(model.tokenPlace.text)
        #expect(words.contains("on your own page") == isSameUser, "\(words)")
        #expect(words.contains("It belongs to another user") != isSameUser, "\(words)")
    }

    /// The token was deleted elsewhere. The session is still open, but its lists do not load any more.
    @Test func aDeadLoginDoesNotLeadToItsOwnPage() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        scene.app.transport.answer(200, userWithTokens)
        scene.app.model.lock()
        await scene.app.model.unlock()
        guard case .ready(let session) = scene.app.model.phase else { throw APIError.unexpectedResponse }
        scene.app.transport.answer(401)
        await UserStore(session: session).load()
        let model = await scene.connectToBrowserStep(to: home)
        scene.server.fail("POST /api/users/user-one/tokens", URLError(.timedOut))
        await model.signInWithBrowser()
        #expect(text(model.tokenPlace.text) == "You can delete access tokens in the NetBird dashboard.")
        // It works again, for example after a problem on the server.
        scene.app.transport.answer(200, "[]")
        await UserStore(session: session).load()
        #expect(text(model.tokenPlace.text).contains("on your own page"))
    }

    @Test func aPastedOldTokenIsNeverDeleted() async throws {
        let (scene, home) = try await signedIn(with: secret)
        let model = await scene.connectToBrowserStep(to: home)
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(!model.oldTokenMayRemain)
        #expect(!scene.server.lines.contains { $0.hasPrefix("DELETE") })
    }

    @Test func theSameTokenPastedAgainIsNotDeleted() async throws {
        let (scene, home) = try await signedIn(with: earlier)
        let model = await scene.connectToTokenStep(to: home)
        model.tokenText = "nbp_earlier"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(!scene.server.lines.contains { $0.hasPrefix("DELETE") })
    }

    // MARK: Saving

    /// The login counts already. Another token would only be one more that nobody uses.
    @Test func aRetryForTheListCreatesNoSecondToken() async throws {
        let scene = try offering()
        scene.app.credentials.put(secret, for: scene.address)
        let model = await scene.connectToBrowserStep()
        scene.breakServerList()
        await model.signInWithBrowser()
        #expect(model.problem == .notListed)
        #expect(scene.saved?.secret == "nbp_own")
        #expect(!scene.server.lines.contains { $0.hasPrefix("DELETE") })

        scene.app.keychain.work()
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(model.expiresAt != nil)
        #expect(scene.server.lines.filter { $0 == creation }.count == 1)
        #expect(scene.sheet.opened.count == 1)
        #expect(scene.app.list.servers.map(\.address) == [scene.address])
    }

    @Test func aServerRemovedDuringTheLoginStaysRemoved() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToBrowserStep(to: home)
        try scene.app.list.remove(home, everywhere: true)
        await model.signInWithBrowser()
        #expect(model.problem == .serverGone(leftover: nil))
        #expect(model.step == .address)
        #expect(scene.saved == nil)
        #expect(scene.app.list.servers.isEmpty)
        #expect(scene.server.sent.last?.line == deletion)
    }
}

private extension URLRequest {
    nonisolated var isOwn: Bool { value(forHTTPHeaderField: "Authorization") == "Token nbp_own" }
}

/// Loses the requests that the test picks.
private nonisolated struct Faulty: HTTPTransport {
    let server: FakeServer
    let address: ServerAddress
    let loses: @Sendable (URLRequest) -> Bool

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if loses(request) { throw URLError(.timedOut) }
        return try await server.transport(for: address, pin: nil).send(request)
    }
}
