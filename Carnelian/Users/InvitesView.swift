import NetBirdKit
import SwiftUI

/// The invites that nobody has used yet.
struct InvitesView: View {
    let model: InvitesModel
    let session: ServerSession
    let close: () -> Void
    @State private var warning: ChangeWarning?
    @State private var position = ScrollPosition()

    static let title = LocalizedStringResource("Invites", comment: "Title of the list of open invites for new users, and the row that opens it.")

    var body: some View {
        // In place of the list, because a sheet cannot open while the question is still on its way out.
        if let secret = model.secret {
            SecretPage(secret: secret, wayBack: secret.kind.wayBack(in: session)) { model.forgetSecret() }
        } else {
            NavigationStack {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.background)
                    .navigationTitle(Text(plain: Self.title))
                    .navigationBarTitleDisplayMode(.inline)
                    .solidTopBar()
                    .toolbar { DoneButton(action: close) }
            }
            .tint(Theme.accent)
            .interactiveDismissDisabled(model.isRunning)
            .confirmChange(item: $warning)
            .showsReport(model.noticeCount, at: $position) { report }
            .task { await model.refresh() }
        }
    }

    private var report: [LocalizedStringResource] {
        if model.dashboard.isNotStored { return [DashboardField.notStored] }
        return model.failure.map { [$0.title] + $0.sentences } ?? []
    }

    @ViewBuilder private var content: some View {
        if let visible = model.visible {
            Page {
                if model.dashboard.isNotStored { Notice { Text(plain: DashboardField.notStored) } }
                if let failure = model.failure {
                    Notice {
                        Text(plain: failure.title)
                            .font(.headline)
                        Sentences(texts: failure.sentences)
                        if let quote = failure.quote { Text(verbatim: quote) }
                    }
                }
                if let problem = model.invites.problem {
                    NotLoaded(LocalizedStringResource("Invites not loaded", comment: "Title of a notice. The reason follows."), problem: problem)
                }
                if let note = model.invites.list?.skippedNote { Notice { Text(plain: note) } }
                if model.isLocalLoginDisabled {
                    Notice { Text("Local logins are switched off in this network, so nobody can use an invite.", comment: "Notice above the list of invites.") }
                }
                if visible.isEmpty {
                    Text("There are no open invites.", comment: "In place of the list of invites.")
                } else {
                    LazyVStack(spacing: 16) {
                        ForEach(visible) { InviteCard(invite: $0, model: model, session: session, warning: $warning) }
                    }
                    if model.offers(.renew, session) { DashboardField(input: model.dashboard) }
                }
            }
            .scrollPosition($position)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await model.refresh() }
        } else if let problem = model.invites.problem, !model.invites.isLoading {
            ErrorView(error: problem) { Task { await model.refresh() } }
        } else {
            ProgressView()
        }
    }
}

private struct InviteCard: View {
    let invite: UserInvite
    let model: InvitesModel
    let session: ServerSession
    @Binding var warning: ChangeWarning?

    var body: some View {
        Card {
            RowLabel {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: invite.displayName)
                        .fontWeight(.medium)
                    if let email = invite.email, !email.isEmpty, email != invite.displayName { detail(Text(name: email)) }
                    if let role = invite.role { detail(Text(plain: UserRole.title(role))) }
                    let groups = model.groupNames(of: invite)
                    if !groups.isEmpty { detail(Text(name: groups.joined(separator: ", "))) }
                    state
                    if let count = model.missingGroupCount(of: invite), count > 0 {
                        StatusLabel(LocalizedStringResource("\(count) groups are gone", comment: "On an invite. The placeholder is a number. The new user should join these groups, but they were deleted."), symbol: "exclamationmark.triangle", tone: .attention)
                    } else if model.hasUnknownGroups(invite) {
                        StatusLabel(LocalizedStringResource("Carnelian could not read all groups of this invite.", comment: "On an invite. The new user joins groups that the app does not find in its list, and it does not know whether they were deleted."), symbol: "questionmark.circle", tone: .neutral)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if model.offers(.renew, session) {
                RowSeparator()
                action(.renew, InviteQuestions.renewTitle)
            }
            if model.offers(.delete, session) {
                RowSeparator()
                action(.delete, InviteQuestions.deleteTitle)
            }
        }
    }

    private func detail(_ text: Text) -> some View {
        text
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }

    @ViewBuilder private var state: some View {
        if let date = invite.expiresAt { detail(Text(plain: expiry(date))) }
        switch InvitesModel.isExpired(invite) {
        case true?: StatusLabel(LocalizedStringResource("Expired", comment: "State of an invite, an access token or a setup key that does not work any more, because its time is over. Also the filter that shows all setup keys in this state. The word stands alone, so a form without a gender is fine."), symbol: "clock.badge.xmark", tone: .attention)
        case false?: StatusLabel(LocalizedStringResource("Not used yet", comment: "State of an invite that can still be used."), symbol: "envelope.open", tone: .positive)
        case nil: StatusLabel(LocalizedStringResource("Unknown", comment: "State or value, in place of something that the server does not tell, for example the state of a peer, a user, a policy or a setup key, or the ports of a policy. It is used for nouns of every gender, so use a form without a gender, like 'Not known'."), symbol: "questionmark.circle", tone: .neutral)
        }
    }

    private func expiry(_ date: Date) -> LocalizedStringResource {
        let text = date.formatted(date: .long, time: .shortened)
        return InvitesModel.isExpired(invite) == true
            ? LocalizedStringResource("Expired on \(text)", comment: "On an invite, an access token or a setup key. The placeholder is a date with the time.")
            : LocalizedStringResource("Expires on \(text)", comment: "On an invite, an access token or a setup key. The placeholder is a date.")
    }

    private func action(_ action: InvitesModel.Action, _ title: LocalizedStringResource) -> some View {
        ActionRow(title) { warning = model.warning(for: action, invite) }
            .disabled(model.isRunning || action == .renew && model.dashboard.address == nil)
            // Two invites on the page have the same buttons.
            .accessibilityLabel(Text(name: "\(String(localized: title)), \(invite.displayName)"))
    }
}
