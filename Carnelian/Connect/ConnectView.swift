import NetBirdKit
import SwiftUI

/// The screens from an address to a saved login.
struct ConnectView: View {
    @Bindable var model: ConnectModel
    /// Leaves this way for the settings of a server.
    var openSettings: (ServerRecord) -> Void = { _ in }
    @State private var isHelpShown = false
    @State private var certificateCheck: CertificateCheck?
    @State private var isCertificateReplaced = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background)
                .navigationBarTitleDisplayMode(.inline)
                .solidTopBar()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { leadingButton }
                }
        }
        // A swipe would throw away what was typed or a login that is under way.
        .interactiveDismissDisabled(model.step != .done && (model.isWorking || model.step != .address))
        .onChange(of: scenePhase) { if scenePhase == .active { model.checkPasscode() } }
        .onChange(of: model.problem) {
            guard let problem = model.problem else { return }
            let text = ConnectProblemText(problem, place: model.tokenPlace)
            let parts = [String(localized: text.title), text.advice.map { String(localized: $0) }, text.quote].compactMap(\.self)
            AccessibilityNotification.Announcement(parts.joined(separator: " ")).post()
        }
        .onChange(of: model.step) {
            guard let text = CertificateWarningText(model.step) else { return }
            AccessibilityNotification.Announcement([text.title, text.advice].map { String(localized: $0) }.joined(separator: " ")).post()
        }
        .onChange(of: model.oldTokenMayRemain) {
            if model.oldTokenMayRemain { AccessibilityNotification.Announcement(String(localized: Self.oldTokenNotice(model.oldTokenPlace))).post() }
        }
        .sheet(isPresented: $isHelpShown) { TokenHelpView(isPinned: model.isPinned) }
    }

    @ViewBuilder private var leadingButton: some View {
        switch model.step {
        case .address:
            Button(action: dismiss.callAsFunction) {
                Text("Cancel", comment: "Button that closes a confirmation without changing anything.")
            }
        case .done:
            EmptyView()
        default:
            Button(action: model.back) {
                Text("Back", comment: "Button to the previous step while connecting to a server.")
            }
            .disabled(model.isCommitting)
        }
    }

    @ViewBuilder private var content: some View {
        if case .certificateChanged(let confirmed, let shown) = model.step {
            certificateChanged(confirmed, shown)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    step
                }
                .foregroundStyle(Theme.ink)
                .padding(24)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            // Every step starts at its top.
            .id(stepNumber)
        }
    }

    private var stepNumber: Int {
        switch model.step {
        case .address: 0
        case .certificate, .certificateHelp, .certificateChanged: 1
        case .method: 2
        case .browser: 3
        case .token: 4
        case .expiry: 5
        case .done: 6
        }
    }

    @ViewBuilder private var step: some View {
        switch model.step {
        case .address: addressStep
        case .certificate(let summary, let reason): certificateStep(summary, reason)
        case .certificateHelp: certificateHelp
        case .certificateChanged: EmptyView()
        case .method(let browserAvailable): methodStep(browserAvailable)
        case .browser: browserStep
        case .token: tokenStep
        case .expiry(let tokens): ExpiryStep(model: model, tokens: tokens)
        case .done: doneStep
        }
    }

    // MARK: Address

    @ViewBuilder private var addressStep: some View {
        if let server = model.server {
            Heading(LocalizedStringResource("Sign in to \(server.name.withBreakPoints)", comment: "Title of the first step for a server that is in the list already. The placeholder is its name."))
        } else {
            Heading(LocalizedStringResource("Add a server", comment: "Title of the first step, and the button that leads to it."))
        }
        if model.problem == .noPasscode {
            ConnectProblemView(.noPasscode, place: model.tokenPlace)
        } else {
            if model.server == nil {
                Text("Enter the address of your NetBird server. It is the one you open the dashboard with.", comment: "Text above the address field.")
                Field(LocalizedStringResource("Server address", comment: "Label of the address field.")) {
                    TextField(text: $model.addressText, prompt: Text(verbatim: "netbird.example.com").foregroundStyle(Theme.secondaryInk)) {
                        Text("Server address", comment: "Label of the address field.")
                    }
                    .keyboardType(.URL)
                    .textContentType(nil)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .onSubmit { Task { await model.checkAddress() } }
                }
            } else if let server = model.server {
                if let old = model.earlierAddress {
                    let text = MovedServerText(old: old, new: server.address)
                    Notice {
                        Text(plain: text.title)
                            .font(.headline)
                        Text(plain: text.advice)
                    }
                }
                Card {
                    Text(name: server.address.origin)
                        .padding(14)
                }
                Text("Carnelian contacts this server only after you continue.", comment: "Below the address of a server that is in the list but has no login here.")
                    .foregroundStyle(Theme.secondaryInk)
            }
            problem
            if case .alreadyListed(let listed) = model.problem {
                WorkButton(LocalizedStringResource("Open it", comment: "Button below the notice that a server is in the list already.")) {
                    dismiss()
                    await model.openListed(listed)
                }
            } else {
                WorkButton(LocalizedStringResource("Continue", comment: "Button to the next step while connecting to a server."), isWorking: model.isWorking) {
                    await model.checkAddress()
                }
            }
        }
    }

    // MARK: Certificate

    /// First on the page, or it would be read after the details, if at all.
    @ViewBuilder private var certificateWarning: some View {
        if let text = CertificateWarningText(model.step) {
            Notice {
                Text(plain: text.title)
                    .font(.headline)
                Text(plain: text.advice)
            }
        }
    }

    @ViewBuilder private func certificateStep(_ summary: CertificateSummary, _ reason: ConnectModel.CertificateReason) -> some View {
        certificateWarning
        Heading(LocalizedStringResource("Is this your server?", comment: "Title of the step that shows an unknown certificate."))
        if reason == .firstVisit { Text("This device does not know the server’s certificate. That is normal for one you made yourself. But someone could also be pretending to be your server, so compare the fingerprint.", comment: "Text above the details of an unknown certificate.") }
        Card {
            Detail(LocalizedStringResource("SHA-256 fingerprint", comment: "Heading above a certificate's fingerprint.")) {
                FingerprintText(summary.sha256)
            }
            Theme.separator.frame(height: 1)
            Detail(LocalizedStringResource("Issued to", comment: "Heading above the name in a certificate.")) { Text(verbatim: summary.subject) }
            Theme.separator.frame(height: 1)
            Detail(LocalizedStringResource("Issued by", comment: "Heading above the name of a certificate's issuer.")) { Text(verbatim: summary.issuer) }
            if let end = summary.validUntil {
                Theme.separator.frame(height: 1)
                Detail(LocalizedStringResource("Valid until", comment: "Heading above the date a certificate ends.")) {
                    Text(end, format: .dateTime.day().month(.wide).year())
                }
            }
        }
        FingerprintCommand()
        problem
        WorkButton(LocalizedStringResource("Same fingerprint, trust it", comment: "Button that accepts a certificate after the user compared its fingerprint."), isWorking: model.isWorking) {
            await model.confirmCertificate()
        }
    }

    @ViewBuilder private var certificateHelp: some View {
        certificateWarning
        Heading(LocalizedStringResource("Install the certificate first", comment: "Title of the help for a certificate that iOS does not accept."))
        Text("iOS does not trust this server’s certificate. At this address an app cannot change that, only you can.", comment: "Text above the steps to install a certificate.")
        Steps([
            LocalizedStringResource("Send the certificate to this device, for example with AirDrop, and open it. If you have your own certificate authority, take its certificate.", comment: "Step 1 of installing a certificate."),
            LocalizedStringResource("Open the Settings app, tap Profile Downloaded and install it.", comment: "Step 2 of installing a certificate. 'Profile Downloaded' is the entry in the iOS Settings app, use Apple's translation."),
            LocalizedStringResource("Go to Settings > General > About > Certificate Trust Settings and switch on full trust for it.", comment: "Step 3 of installing a certificate. Use Apple's names from the iOS Settings app."),
        ])
        Text("Or give the server a publicly trusted certificate, for example from Let’s Encrypt. Then there is nothing to install.", comment: "Text below the steps to install a certificate.")
        problem
        WorkButton(LocalizedStringResource("Check again", comment: "Button that looks at the server's certificate once more."), isWorking: model.isWorking) { await lookAgain() }
    }

    /// A listed server has the step to accept the new certificate in its settings. This one has no settings.
    private func certificateChanged(_ confirmed: String, _ shown: String) -> some View {
        ErrorView(
            error: .certificateChanged(old: confirmed, new: shown),
            advice: model.listedServer != nil ? nil : LocalizedStringResource("This is not the certificate you confirmed. Someone may be trying to read the connection. Do not continue unless you know it was replaced.", comment: "Warning text under the changed certificate title, for a server that is not in the list."),
            retry: checkAgain
        ) {
            if let server = model.listedServer {
                PlainButton(LocalizedStringResource("Settings of this server", comment: "Button below an error. Leads to the page where one can sign in again, rename or remove the server.")) { openSettings(server) }
            }
            if let check = model.certificateCheck() {
                PlainButton(LocalizedStringResource("I replaced the certificate", comment: "Button below a certificate warning. Leads to a page that compares both certificates and asks.")) {
                    certificateCheck = check
                }
            }
        }
        .sheet(item: $certificateCheck) {
            if isCertificateReplaced { checkAgain() }
        } content: { check in
            NavigationStack { CertificateCheckView(check: check, isSheet: true) }
                .onChange(of: check.state) { if case .replaced = check.state { isCertificateReplaced = true } }
        }
    }

    private func checkAgain() { Task { await lookAgain() } }

    private func lookAgain() async {
        model.back()
        await model.checkAddress()
    }

    // MARK: Way to sign in

    @ViewBuilder private func methodStep(_ browserAvailable: Bool) -> some View {
        Heading(LocalizedStringResource("How do you want to sign in?", comment: "Title of the step with the ways to sign in."))
        if browserAvailable {
            Choice(
                symbol: "safari",
                title: LocalizedStringResource("With the browser", comment: "A way to sign in."),
                text: LocalizedStringResource("Sign in once on the login page of your server. Carnelian then creates its own access token.", comment: "Text below 'With the browser'."),
                action: model.chooseBrowser
            )
        }
        Choice(
            symbol: "key",
            title: LocalizedStringResource("With an access token", comment: "A way to sign in."),
            text: LocalizedStringResource("Paste a token that you created in the NetBird dashboard.", comment: "Text below 'With an access token'."),
            action: model.chooseToken
        )
        if model.isPinned {
            Text("Signing in with the browser is not possible here, because the browser does not know the fingerprint you confirmed.", comment: "Note on the step with the ways to sign in, when the user confirmed the server's certificate by its fingerprint. Only an access token is offered then.")
                .foregroundStyle(Theme.secondaryInk)
        } else if !browserAvailable {
            Text("Signing in with the browser is not possible here. It needs NetBird’s built-in login and the address the server itself uses.", comment: "Note when a server offers no browser login the app can use.")
                .foregroundStyle(Theme.secondaryInk)
        }
        problem
    }

    // MARK: Browser

    @ViewBuilder private var browserStep: some View {
        Heading(LocalizedStringResource("Sign in with the browser", comment: "Title of the step before the login page opens."))
        Text("After you sign in, Carnelian creates an access token for itself. Only this token is saved, and only on this device. The browser login is thrown away.", comment: "Text of the step before the login page opens.")
        Field(LocalizedStringResource("Days until the token expires", comment: "Label of a number field.")) {
            TextField(value: $model.days, format: .number.grouping(.never)) {
                Text("Days until the token expires", comment: "Label of a number field.")
            }
            .keyboardType(.numberPad)
        }
        Text("1 to 365 days. After that you sign in again.", comment: "Hint below the number of days an access token lasts.")
            .foregroundStyle(Theme.secondaryInk)
        problem
        if model.isListingLeft {
            listAgain
        } else {
            WorkButton(LocalizedStringResource("Open the login page", comment: "Button that opens the server's login page in a browser sheet."), isWorking: model.isWorking) {
                await model.signInWithBrowser()
            }
            PlainButton(LocalizedStringResource("Use an access token instead", comment: "Button to the other way to sign in."), action: model.chooseToken)
                .disabled(model.isWorking)
        }
    }

    // MARK: Token

    @ViewBuilder private var tokenStep: some View {
        Heading(LocalizedStringResource("Paste an access token", comment: "Title of the step with the token field."))
        Field(LocalizedStringResource("Access token", comment: "Label of the token field.")) {
            SecureField(text: $model.tokenText, prompt: Text(verbatim: "nbp_…").foregroundStyle(Theme.secondaryInk)) {
                Text("Access token", comment: "Label of the token field.")
            }
            .textContentType(nil)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.continue)
            .onSubmit { Task { await model.signInWithToken() } }
        }
        problem
        if model.isListingLeft {
            listAgain
        } else {
            WorkButton(LocalizedStringResource("Sign in", comment: "Button that signs in to a server."), isWorking: model.isWorking) {
                await model.signInWithToken()
            }
        }
        PlainButton(LocalizedStringResource("How do I create a token?", comment: "Button that opens the help about access tokens.")) { isHelpShown = true }
    }

    private var listAgain: some View {
        WorkButton(LocalizedStringResource("Try again", comment: "Button under an error. Repeats the request that failed."), isWorking: model.isWorking) {
            await model.listServer()
        }
    }

    // MARK: Done

    /// It can appear a moment after the step.
    /// The settings of the server keep it until the user has confirmed it there.
    static func oldTokenNotice(_ place: TokenPlace) -> LocalizedStringResource {
        LocalizedStringResource(paragraphs: [
            LocalizedStringResource("An older Carnelian token may still exist on the server.", comment: "Notice after signing in again, also in the settings of the server. The app could not delete the access token it used before."),
            place.text,
        ])
    }

    @ViewBuilder private var doneStep: some View {
        Heading(LocalizedStringResource("You are signed in", comment: "Title of the last step."))
        if let expiresAt = model.expiresAt {
            Text(plain: LocalizedStringResource("This login expires on \(expiresAt.formatted(.dateTime.day().month(.wide).year())).", comment: "The placeholder is a date."))
        } else {
            Text("Carnelian does not know when this login expires, so it cannot remind you.", comment: "Text of the last step without an expiry date.")
        }
        if model.oldTokenMayRemain {
            Notice {
                Text(plain: Self.oldTokenNotice(model.oldTokenPlace))
            }
        }
        clipboard
        switch model.reminder {
        case .offered:
            Text("Carnelian can remind you before that. For this, iOS asks whether the app may send notifications.", comment: "Text above the button 'Remind me'. 'Before that' refers to the expiry date above.")
            WorkButton(LocalizedStringResource("Remind me", comment: "Button that turns on reminders before a login expires.")) { await model.remind() }
            PlainButton(LocalizedStringResource("Not now", comment: "Button that finishes without reminders."), action: dismiss.callAsFunction)
        case .scheduled:
            Text("You will get a reminder in time.", comment: "Text after the reminders were set.")
            doneButton
        case .refused:
            Text("Notifications are off for Carnelian, so there is no reminder. You can allow them in the Settings app.", comment: "Text after the user did not allow notifications.")
            doneButton
        case .none:
            doneButton
        }
    }

    @ViewBuilder private var clipboard: some View {
        switch model.clipboard {
        case .untouched: EmptyView()
        case .mayHaveToken:
            Notice {
                Text("If you copied the token, it may still be in the clipboard, where other apps can get at it.", comment: "Notice after signing in with an access token that the user entered. The app does not look into the clipboard. A button to clear it follows.")
            }
            PlainButton(LocalizedStringResource("Clear the clipboard", comment: "Button that empties the clipboard of the device, whatever is in it.")) {
                model.clearClipboard()
                announce([Self.clipboardCleared])
            }
        case .cleared:
            StatusLabel(Self.clipboardCleared, symbol: "checkmark", tone: .positive)
        }
    }

    private static let clipboardCleared = LocalizedStringResource("The clipboard is empty now.", comment: "After the user cleared the clipboard with the button above.")

    private var doneButton: some View {
        WorkButton(LocalizedStringResource("Done", comment: "Button that closes a page.")) { dismiss() }
    }

    @ViewBuilder private var problem: some View {
        if let problem = model.problem { ConnectProblemView(problem, place: model.tokenPlace) }
    }
}

/// The user says which of his tokens he pasted.
private struct ExpiryStep: View {
    let model: ConnectModel
    let tokens: [TokenSummary]
    @State private var chosen: TokenSummary.ID?

    init(model: ConnectModel, tokens: [TokenSummary]) {
        self.model = model
        self.tokens = tokens
        _chosen = State(initialValue: tokens.first?.id)
    }

    var body: some View {
        Heading(LocalizedStringResource("Which token is this?", comment: "Title of the step that asks which access token was pasted."))
        Text("The server does not say which token you pasted. Carnelian asks only to remind you before it expires.", comment: "Text above the list of the user's access tokens.")
        Card {
            ForEach(tokens) { token in
                if token != tokens.first { Theme.separator.frame(height: 1) }
                ChoiceRow(isChosen: token.id == chosen) { chosen = token.id } content: { row(token) }
            }
        }
        if let problem = model.problem { ConnectProblemView(problem, place: model.tokenPlace) }
        WorkButton(LocalizedStringResource("Continue", comment: "Button to the next step while connecting to a server."), isWorking: model.isWorking) {
            await model.finish(choosing: tokens.first { $0.id == chosen })
        }
        PlainButton(LocalizedStringResource("Skip", comment: "Button that goes on without choosing a token.")) {
            Task { await model.finish(choosing: nil) }
        }
        .disabled(model.isWorking)
    }

    @ViewBuilder private func row(_ token: TokenSummary) -> some View {
        Text(verbatim: token.name)
            .font(.body.weight(.medium))
        Group {
            if let end = token.expiresAt {
                Text(plain: LocalizedStringResource("Expires on \(end.formatted(date: .abbreviated, time: .omitted))", comment: "On an invite, an access token or a setup key. The placeholder is a date."))
            }
            if let used = token.lastUsed {
                Text(plain: LocalizedStringResource("Last used on \(used.formatted(date: .abbreviated, time: .shortened))", comment: "Below the name of an access token. The placeholder is a date with the time."))
            } else {
                Text("Never used", comment: "State of an access token or a setup key. The word stands alone, so a form without a gender is fine.")
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.secondaryInk)
    }
}

struct TokenHelpView: View {
    /// The user confirmed the certificate, so the browser on this device would warn about it.
    let isPinned: Bool
    @Environment(\.dismiss) private var dismiss

    static func steps(isPinned: Bool) -> [LocalizedStringResource] {
        [
            isPinned
                ? LocalizedStringResource("On a device that already trusts the server’s certificate, open the NetBird dashboard and sign in. The browser on this device would only warn you.", comment: "Step 1 of creating an access token, when the user confirmed the server's certificate by its fingerprint in this app. The browser does not know that.")
                : LocalizedStringResource("Open the NetBird dashboard in a browser and sign in.", comment: "Step 1 of creating an access token."),
            LocalizedStringResource("Open Users in the menu and choose your own user.", comment: "Step 2 of creating an access token. 'Users' is the name in the NetBird dashboard, keep it in English."),
            LocalizedStringResource("Under Access Tokens, create a token just for this app. Give it a number of days until it expires, for example 90.", comment: "Step 3 of creating an access token. 'Access Tokens' is the name in the NetBird dashboard, keep it in English."),
            isPinned
                ? LocalizedStringResource("Copy the token right away, the dashboard shows it only once. Then bring it to this device, for example with your password manager, and paste it here.", comment: "Step 4 of creating an access token on another device.")
                : LocalizedStringResource("Copy the token right away, the dashboard shows it only once. Then paste it here.", comment: "Step 4 of creating an access token."),
        ]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Heading(LocalizedStringResource("Create an access token", comment: "Title of the help about access tokens."))
                    Steps(Self.steps(isPinned: isPinned))
                    Notice {
                        Text("Use the token of a normal user. Carnelian cannot sign in with the token of a service user.", comment: "Warning in the help about access tokens. A service user is a NetBird user for programs.")
                    }
                }
                .foregroundStyle(Theme.ink)
                .padding(24)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar {
                DoneButton(action: dismiss.callAsFunction)
            }
        }
    }
}

// MARK: Parts

private struct Steps: View {
    let texts: [LocalizedStringResource]
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ texts: [LocalizedStringResource]) { self.texts = texts }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        Card {
            ForEach(texts.indices, id: \.self) { index in
                if index > 0 { Theme.separator.frame(height: 1) }
                layout {
                    Text(index + 1, format: .number)
                        .font(.headline)
                        .foregroundStyle(Theme.accent)
                    Text(plain: texts[index])
                }
                .padding(14)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct Choice: View {
    let symbol: String
    let title, text: LocalizedStringResource
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        Button(action: action) {
            Card {
                layout {
                    Image(systemName: symbol)
                        .foregroundStyle(Theme.accent)
                        .frame(minWidth: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(plain: title)
                            .font(.headline)
                        Text(plain: text)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(14)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
