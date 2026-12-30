import NetBirdKit
import SwiftUI

/// The access tokens of one user.
struct TokensView: View {
    @Bindable var model: TokensModel
    let session: ServerSession
    let close: () -> Void
    @State private var warning: ChangeWarning?
    @State private var position = ScrollPosition()

    static let title = LocalizedStringResource("Access tokens", comment: "Title of the list of a user's access tokens, and the row that opens it.")

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
                .navigationTitle(Text(plain: Self.title))
                .navigationBarTitleDisplayMode(.inline)
                .solidTopBar()
                .toolbar {
                    if model.offersNew(session), model.list != nil {
                        ToolbarItem(placement: .primaryAction) {
                            Button { Task { await model.startNew(session) } } label: {
                                Label { Text(plain: NewTokenView.title) } icon: { Image(systemName: "plus") }
                            }
                            .disabled(model.isPreparing || model.isRunning)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: close) { Text("Done", comment: "Button that closes a page.") }
                    }
                }
        }
        .tint(Theme.accent)
        .interactiveDismissDisabled(model.isRunning)
        .confirmChange(item: $warning)
        .sheet(isPresented: $model.isFormOpen, onDismiss: formClosed) { NewTokenView(model: model, session: session) }
        .showsReport(model.noticeCount, at: $position) { report }
        .showsReport(model.unseenCount, at: $position) { model.unseen.last.map { [UnseenSecret.title] + $0.sentences(in: session) } ?? [] }
        .task { await model.refresh() }
    }

    /// Somebody may have used the new token while its page was open.
    private func formClosed() {
        if model.comesBack() { return }
        model.forgetSecret()
        Task { await model.refresh() }
    }

    private var report: [LocalizedStringResource] {
        if model.isShutOut { return Self.shutOut }
        if let failure = model.failure { return [failure.title, failure.text] }
        if !model.lostTokens.isEmpty { return [Self.lostTitle] + lostSentences }
        if model.finding == .unknown { return [NewTokenView.unknownTitle, Self.unknownText] }
        return model.loadProblem == nil ? [] : [Self.notLoaded]
    }

    // MARK: Notices

    private static let notLoaded = LocalizedStringResource("Access tokens not loaded", comment: "Title of a notice. The reason follows.")
    private static let shutOut = [
        LocalizedStringResource("The server does not take this login any more", comment: "Title of a notice after an access token was deleted. It was probably the one the app signs in with."),
        LocalizedStringResource("The token you deleted was probably the one Carnelian signs in with. Open the settings of this server in the app and sign in again.", comment: "Below 'The server does not take this login any more'."),
    ]
    private static let lostTitle = LocalizedStringResource("The new token did not arrive", comment: "Title of a notice. The server made an access token, but the app did not get it.")
    private static let unknownText = LocalizedStringResource("It did not arrive here, and Carnelian could not find out whether the server made one. Load this list again. If there is a new token in it, nobody has seen it, and it should be deleted.", comment: "Notice above the list of access tokens, below 'The token may have been created'.")

    private var lostSentences: [LocalizedStringResource] {
        let lost = model.lostTokens
        return lost.map { LocalizedStringResource("“\($0.displayName.withBreakPoints)” is in the list now, but nobody has seen the token itself, and it cannot be shown any more.", comment: "Below 'The new token did not arrive'. The placeholder is the name of an access token.") } + [
            lost.contains { model.offersDeleting($0, session) }
                ? LocalizedStringResource("Delete it. After that you can create a new one.", comment: "Below 'The new token did not arrive'.")
                : LocalizedStringResource("Somebody who may delete access tokens should delete it.", comment: "Below 'The new token did not arrive', if the user of the app may not do it."),
        ]
    }

    @ViewBuilder private var notices: some View {
        if model.isShutOut {
            ReportNotice(title: Self.shutOut[0], sentences: [Self.shutOut[1]])
        } else {
            if let failure = model.failure {
                Notice {
                    Text(plain: failure.title)
                        .font(.headline)
                    Text(plain: failure.text)
                    if let quote = failure.quote { Text(verbatim: quote) }
                }
            }
            if let problem = model.loadProblem { NotLoaded(Self.notLoaded, problem: problem) }
        }
        UnseenNotices(unseen: model.unseen, session: session)
        if !model.lostTokens.isEmpty { ReportNotice(title: Self.lostTitle, sentences: lostSentences) }
        if model.finding == .unknown { ReportNotice(title: NewTokenView.unknownTitle, sentences: [Self.unknownText]) }
        if let note = model.list?.skippedNote { Notice { Text(plain: note) } }
    }

    // MARK: The list

    @ViewBuilder private var content: some View {
        if let visible = model.visible {
            Page {
                notices
                if visible.isEmpty {
                    Text("There are no access tokens.", comment: "In place of the list of a user's access tokens.")
                } else {
                    LazyVStack(spacing: 16) {
                        ForEach(visible) { TokenCard(token: $0, model: model, session: session, warning: $warning) }
                    }
                }
            }
            .scrollPosition($position)
            .refreshable { await model.refresh() }
        } else if let problem = model.loadProblem, !model.isLoading {
            ErrorView(error: problem) { Task { await model.refresh() } }
        } else {
            ProgressView()
        }
    }
}

private struct TokenCard: View {
    let token: AccessToken
    let model: TokensModel
    let session: ServerSession
    @Binding var warning: ChangeWarning?

    var body: some View {
        Card {
            RowLabel {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: token.displayName)
                        .fontWeight(.medium)
                    if let date = token.expiresAt { detail(expiry(date)) }
                    if let used = token.lastUsed {
                        detail(LocalizedStringResource("Last used on \(used.formatted(date: .abbreviated, time: .shortened))", comment: "Below the name of an access token. The placeholder is a date with the time."))
                    } else if token.isUnused {
                        detail(LocalizedStringResource("Never used", comment: "Below the name of an access token."))
                    }
                    if token.isExpired() {
                        StatusLabel(LocalizedStringResource("Expired", comment: "State of an invite whose link does not work any more, and of an access token."), symbol: "clock.badge.xmark", tone: .attention)
                    }
                    if model.isInUse(token) {
                        StatusLabel(LocalizedStringResource("Used by Carnelian", comment: "Mark on the access token the app signs in with."), symbol: "checkmark.circle", tone: .positive)
                        detail(LocalizedStringResource("To delete it, sign out in the settings of this server.", comment: "On the access token the app signs in with. It cannot be deleted here."))
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if model.offersDeleting(token, session) {
                RowSeparator()
                ActionRow(TokenQuestions.deleteTitle) { warning = model.warning(for: token, session) }
                    .disabled(model.isRunning)
                    // Two tokens on the page have the same button.
                    .accessibilityLabel(Text(name: "\(String(localized: TokenQuestions.deleteTitle)), \(token.displayName)"))
            }
        }
    }

    private func detail(_ text: LocalizedStringResource) -> some View {
        Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }

    private func expiry(_ date: Date) -> LocalizedStringResource {
        let text = date.formatted(date: .long, time: .shortened)
        return token.isExpired()
            ? LocalizedStringResource("Expired on \(text)", comment: "On an invite or an access token. The placeholder is a date with the time.")
            : LocalizedStringResource("Expires on \(text)", comment: "Below the name of an access token, and on an invite. The placeholder is a date.")
    }
}

/// The form for a new token, and in its place the token.
private struct NewTokenView: View {
    @Bindable var model: TokensModel
    let session: ServerSession
    @State private var warning: ChangeWarning?

    static let title = ShownSecret.Kind.accessTokenTitle
    static let unknownTitle = LocalizedStringResource("The token may have been created", comment: "Title of a notice. The server did not confirm a new access token.")
    private static let nameTitle = LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer or a group.")
    private static let daysTitle = LocalizedStringResource("Days until the token expires", comment: "Label of a number field.")

    var body: some View {
        if let secret = model.secret {
            SecretPage(secret: secret, wayBack: secret.kind.wayBack(in: session)) { model.isFormOpen = false }
        } else {
            form
        }
    }

    private var form: some View {
        FormShell(
            title: Self.title, canSave: model.canCreate, isSaving: model.isRunning, hasChanges: model.hasChanges, isDone: false,
            attemptCount: model.attemptCount, noticeCount: model.attemptCount, questionCount: 0, result: result, question: { nil }, warning: $warning,
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            save: { Task { await model.create(session) } }, finish: {}
        ) {
            if let notice {
                Notice {
                    Text(plain: notice.title)
                        .font(.headline)
                    Text(plain: notice.text)
                    if let quote = notice.quote { Text(verbatim: quote) }
                }
            }
            Text(plain: ShownSecret.Kind.tokenPower(user: model.isMe ? nil : model.user?.displayName))
            Field(Self.nameTitle) {
                TextField(text: $model.name) { Text(plain: Self.nameTitle) }
                    .autocorrectionDisabled()
                    .submitLabel(.done)
            }
            VStack(alignment: .leading, spacing: 6) {
                Field(Self.daysTitle) {
                    TextField(value: $model.days, format: .number.grouping(.never)) { Text(plain: Self.daysTitle) }
                        .keyboardType(.numberPad)
                }
                if !model.hasRightDays {
                    FieldHint(LocalizedStringResource("Enter 1 to 365 days", comment: "Error title. The server creates access tokens for 1 to 365 days only."))
                }
            }
        }
    }

    private var notice: (title: LocalizedStringResource, text: LocalizedStringResource, quote: String?)? {
        switch model.finding {
        case .unknown?:
            (Self.unknownTitle, LocalizedStringResource("It did not arrive here, and Carnelian could not find out whether the server made one. If you save again, Carnelian looks at the list first.", comment: "Notice in the form for a new access token, below 'The token may have been created'."), nil)
        case .notThere?:
            (LocalizedStringResource("The token is not in the list", comment: "Title of a notice in the form for a new access token."), LocalizedStringResource("It did not arrive here, and the list has no new token with this name. You can try again.", comment: "Below 'The token is not in the list'."), nil)
        case nil:
            model.problem.map { (LocalizedStringResource("The token was not created", comment: "Error title above the form for a new access token. The reason follows."), $0.reasonForInvites.text, $0.reasonForInvites.quote) }
        }
    }

    private func result() -> [LocalizedStringResource] { notice.map { [$0.title, $0.text] } ?? [] }
}
