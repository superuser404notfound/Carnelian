import AuthenticationServices
import UIKit

enum LoginSheetError: Error {
    case dismissed
    case failed
}

/// The system's browser sheet, behind a protocol so tests need no browser.
protocol LoginSheet {
    /// Returns the address that ended the sheet. Cancelling the task closes it.
    func open(_ url: URL, callbackScheme: String) async throws(LoginSheetError) -> URL
}

struct SystemLoginSheet: LoginSheet {
    func open(_ url: URL, callbackScheme: String) async throws(LoginSheetError) -> URL {
        guard let anchor = Self.anchor() else { throw .failed }
        let presentation = Presentation(anchor: anchor)
        let result = await withTaskCancellationHandler {
            await presentation.run(url, callbackScheme)
        } onCancel: {
            Task { @MainActor in presentation.cancel() }
        }
        return try result.get()
    }

    /// The window the user is in. The privacy shield's window sits on a level of its own.
    private static func anchor() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .filter { $0.windowLevel == .normal && !$0.isHidden }
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }
}

/// One showing of the sheet. The system keeps no strong reference to a session, so this does.
private final class Presentation: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: UIWindow
    private var session: ASWebAuthenticationSession?
    private var waiting: CheckedContinuation<Result<URL, LoginSheetError>, Never>?

    init(anchor: UIWindow) { self.anchor = anchor }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }

    func run(_ url: URL, _ scheme: String) async -> Result<URL, LoginSheetError> {
        await withCheckedContinuation { continuation in
            guard !Task.isCancelled else { return continuation.resume(returning: .failure(.dismissed)) }
            waiting = continuation
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { @Sendable url, error in
                let isDismissed = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                Task { @MainActor in self.end(url.map { .success($0) } ?? .failure(isDismissed ? .dismissed : .failed)) }
            }
            // Leaves no login behind in Safari, and skips the question whether the app may sign in.
            session.prefersEphemeralWebBrowserSession = true
            session.presentationContextProvider = self
            self.session = session
            if !session.start() { end(.failure(.failed)) }
        }
    }

    func cancel() {
        session?.cancel()
        // The system does not call back after this.
        end(.failure(.dismissed))
    }

    private func end(_ result: Result<URL, LoginSheetError>) {
        waiting?.resume(returning: result)
        waiting = nil
        session = nil
    }
}
