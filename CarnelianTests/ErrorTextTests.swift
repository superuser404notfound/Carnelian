import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

@MainActor
struct ErrorTextTests {
    nonisolated static let everyError: [APIError] = [
        .unreachable, .certificateRejected, .certificateChanged(old: "AA:BB", new: "CC:DD"), .unauthorized, .forbidden,
        .notFound, .unsupportedByServer, .rejected(message: "name already taken"), .serverFailure(status: 502),
        .unexpectedResponse, .redirectRefused, .readOnly, .outcomeUnknown,
        .clientCertificateRequired, .deadlinePassed,
    ]

    @Test(arguments: everyError)
    func everyErrorSaysWhatToDo(_ error: APIError) {
        let text = ErrorText(error)
        let title = String(localized: text.title)
        let advice = String(localized: text.advice)
        #expect(!title.isEmpty)
        #expect(!advice.isEmpty)
        #expect(title != advice)
    }

    @Test func unreachableMentionsTheVPN() {
        #expect(String(localized: ErrorText(.unreachable).advice)
            == "Check the address and whether this device needs the VPN to reach the server.")
    }

    @Test func lostSaveShowsWhatTheServerHas() {
        let text = ErrorText(.outcomeUnknown)
        #expect(String(localized: text.advice) == "The connection dropped while saving. This is what the server has now.")
        // "Try again" would read as "save again", and a write is never repeated.
        #expect(String(localized: text.retryTitle) == "Reload")
    }

    @Test func refusedLoginIsNotCalledRemoved() {
        let text = ErrorText(.unauthorized)
        let both = (String(localized: text.title) + " " + String(localized: text.advice)).lowercased()
        for word in ["removed", "deleted", "signed out"] {
            #expect(!both.contains(word))
        }
    }

    @Test func serverMessageStaysPlainText() {
        let message = "**bold** %@ [link](https://example.com)"
        #expect(ErrorText(.rejected(message: message)).quote == "“\(message)”")
    }

    @Test func emptyServerMessageIsLeftOut() {
        #expect(ErrorText(.rejected(message: " \n")).quote == nil)
        #expect(ErrorText(.forbidden).quote == nil)
    }

    @Test func endlessServerMessageIsCut() throws {
        let quote = try #require(ErrorText(.rejected(message: String(repeating: "a", count: 5000))).quote)
        #expect(quote == "“" + String(repeating: "a", count: 500) + "…”")
    }

    @Test func changedCertificateWarnsAndShowsBothFingerprints() {
        let text = ErrorText(.certificateChanged(old: "AA:BB", new: "CC:DD"))
        #expect(String(localized: text.title).localizedCaseInsensitiveContains("warning"))
        #expect(text.fingerprints?.confirmed == "AA:BB")
        #expect(text.fingerprints?.shown == "CC:DD")
        #expect(ErrorText(.certificateRejected).fingerprints == nil)
        #expect(String(localized: text.advice).hasSuffix(
            "If you replaced it yourself, confirm the new one in the settings of this server in the app."
        ))
    }
}
