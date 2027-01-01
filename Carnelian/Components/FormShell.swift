import SwiftUI

/// The sheet around a form: its bar with "Cancel" and "Save", the question before saving, and what VoiceOver says
/// after an attempt that left it open.
struct FormShell<Content: View>: View {
    let title: LocalizedStringResource
    let canSave, isSaving, hasChanges: Bool
    /// The form has nothing left to do.
    let isDone: Bool
    /// Counts the attempts that left the form open, and those of them with a notice.
    let attemptCount, noticeCount: Int
    /// Counts the attempts that stopped because there is something new to ask, which `question` has.
    let questionCount: Int
    /// What the last attempt came to.
    let result: () -> [LocalizedStringResource]
    let question: () -> ChangeWarning?
    @Binding var warning: ChangeWarning?
    let save, finish: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FormPage(noticeCount: noticeCount) { content }
                .disabled(isSaving)
                .scrollDismissesKeyboard(.interactively)
                .background(Theme.background)
                .navigationTitle(Text(plain: title))
                .navigationBarTitleDisplayMode(.inline)
                .solidTopBar()
                .toolbar {
                    // Stands in for the title above, which the bar cuts off between the two buttons of a narrow iPhone ("Change password").
                    // This is the only one on screen and the one VoiceOver reads.
                    ToolbarItem(placement: .principal) {
                        Text(plain: title)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: dismiss.callAsFunction) {
                            Text("Cancel", comment: "Button that closes a confirmation without changing anything.")
                        }
                        .disabled(isSaving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if isSaving {
                            ProgressView()
                        } else {
                            Button(action: save) {
                                Text("Save", comment: "Button that saves a form.")
                            }
                            .disabled(!canSave)
                        }
                    }
                }
        }
        .tint(Theme.accent)
        .interactiveDismissDisabled(isSaving || hasChanges)
        .confirmChange(item: $warning)
        // The question goes first, it would be left without its page.
        .onChange(of: isDone && warning == nil) { if isDone, warning == nil { finish() } }
        .onChange(of: questionCount) { warning = question() }
        .onChange(of: attemptCount) { announce(result()) }
    }
}
