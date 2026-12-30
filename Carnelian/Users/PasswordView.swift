import NetBirdKit
import SwiftUI

/// The form for the own password, and in its place what came of it.
struct PasswordView: View {
    @Bindable var model: PasswordModel
    /// Nil if the user may not see their tokens.
    let openTokens: (() -> Void)?
    let close: () -> Void
    @State private var warning: ChangeWarning?

    static let title = LocalizedStringResource("Change password", comment: "Title of the form for the own password, and the row that opens it.")
    private static let oldTitle = LocalizedStringResource("Old password", comment: "Label of a field.")
    private static let newTitle = ShownSecret.Kind.password(email: "").title
    private static let repeatedTitle = LocalizedStringResource("New password again", comment: "Label of the field that repeats the new password.")

    var body: some View {
        Group {
            switch model.ending {
            case .changed?: changed
            case .unknown?: unknown
            case nil: form
            }
        }
        .onDisappear(perform: model.leave)
    }

    // MARK: The form

    private var form: some View {
        FormShell(
            title: Self.title, canSave: model.canSave, isSaving: model.isSaving, hasChanges: model.hasChanges, isDone: false,
            attemptCount: model.attemptCount, noticeCount: model.attemptCount, questionCount: 0, result: result, question: { nil }, warning: $warning,
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            save: { Task { await model.save() } }, finish: {}
        ) {
            if let reason = model.reason {
                Notice {
                    Text(plain: PasswordModel.failureTitle)
                        .font(.headline)
                    Text(plain: reason.text)
                    if let quote = reason.quote { Text(verbatim: quote) }
                }
            }
            field(Self.oldTitle, text: $model.old, type: .password)
            VStack(alignment: .leading, spacing: 6) {
                field(Self.newTitle, text: $model.new, type: .newPassword)
                hints(model.visibleFlaws.filter { $0 != .notRepeated })
            }
            VStack(alignment: .leading, spacing: 6) {
                field(Self.repeatedTitle, text: $model.repeated, type: .newPassword)
                hints(model.visibleFlaws.filter { $0 == .notRepeated })
            }
        }
    }

    private func result() -> [LocalizedStringResource] { [PasswordModel.failureTitle, model.reason?.text].compactMap(\.self) }

    private func field(_ title: LocalizedStringResource, text: Binding<String>, type: UITextContentType) -> some View {
        Field(title) {
            SecureField(text: text) { Text(plain: title) }
                .textContentType(type)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
        }
    }

    private func hints(_ flaws: [PasswordModel.Flaw]) -> some View {
        ForEach(flaws, id: \.self) { FieldHint($0.text) }
    }

    // MARK: What came of it

    private var changed: some View {
        Outcome(
            title: LocalizedStringResource("The password was changed", comment: "Title of a page after the own password was changed, also of a note after unlocking the app."),
            text: LocalizedStringResource(paragraphs: [
                LocalizedStringResource("Access tokens and logins from before go on working.", comment: "On the page after the own password was changed."),
                openTokens.map { _ in LocalizedStringResource("If somebody else may know the old password, look through your access tokens too.", comment: "On the page after the own password was changed. A button to the list of access tokens follows.") },
            ].compactMap(\.self)),
            action: openTokens.map { _ in LocalizedStringResource("Show the access tokens", comment: "Button that opens the list of the own access tokens.") },
            perform: { openTokens?() }, close: close
        )
    }

    private var unknown: some View {
        Outcome(
            title: LocalizedStringResource("The password may have been changed", comment: "Title of a page. The server did not confirm that it changed the own password."),
            text: PasswordModel.unknownText,
            close: close
        )
    }
}
