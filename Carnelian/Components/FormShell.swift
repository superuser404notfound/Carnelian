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
    @Environment(\.dynamicTypeSize) private var textSize
    /// None before the first layout.
    @State private var width: CGFloat?

    private static var cancelTitle: LocalizedStringResource { LocalizedStringResource("Cancel", comment: "Button that closes a confirmation without changing anything.") }
    private static var saveTitle: LocalizedStringResource { LocalizedStringResource("Save", comment: "Button that saves a form.") }

    private var isTitleInBar: Bool {
        guard let width else { return true }
        return BarTitle.fits(String(localized: title), between: [Self.cancelTitle, Self.saveTitle].map { String(localized: $0) }, width: width, textSize: textSize)
    }

    var body: some View {
        NavigationStack {
            FormPage(noticeCount: noticeCount) {
                if !isTitleInBar { Text(plain: title).font(.headline).accessibilityAddTraits(.isHeader) }
                content
            }
                .disabled(isSaving)
                .scrollDismissesKeyboard(.interactively)
                .background(Theme.background)
                .navigationTitle(Text(plain: title))
                .navigationBarTitleDisplayMode(.inline)
                .solidTopBar()
                .toolbar {
                    // Stands in for the title above, which the bar cuts off between the two buttons of a narrow iPhone ("Change password").
                    // This is the only one on screen and the one VoiceOver reads. If it has no room, it stands at the top of the page.
                    ToolbarItem(placement: .principal) {
                        if isTitleInBar {
                            Text(plain: title)
                                .font(.headline)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .accessibilityAddTraits(.isHeader)
                        } else {
                            // Without it the bar would show the cut off title again.
                            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: dismiss.callAsFunction) {
                            Text(plain: Self.cancelTitle)
                        }
                        .disabled(isSaving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if isSaving {
                            ProgressView()
                        } else {
                            Button(action: save) {
                                Text(plain: Self.saveTitle)
                            }
                            .disabled(!canSave)
                        }
                    }
                }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .tint(Theme.accent)
        .interactiveDismissDisabled(isSaving || hasChanges)
        .confirmChange(item: $warning)
        // The question goes first, it would be left without its page.
        .onChange(of: isDone && warning == nil) { if isDone, warning == nil { finish() } }
        .onChange(of: questionCount) { warning = question() }
        .onChange(of: attemptCount) { announce(result()) }
    }
}

/// Whether a title has room between the two buttons of a bar. At large text the bar drops a title that is too wide
/// without a word, and a smaller one is hard to read long before that.
enum BarTitle {
    static func fits(_ title: String, between buttons: [String], width: CGFloat, textSize: DynamicTypeSize) -> Bool {
        // The text in a bar does not grow any further than this.
        let size = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(min(textSize, .xxxLarge)))
        func measure(_ text: String, _ style: UIFont.TextStyle) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: style, compatibleWith: size)]).width
        }
        // Roughly, from images of an iPhone: 34 points of button around its text, 16 to the edge and 8 to the title.
        let side = (buttons.map { measure($0, .body) }.max() ?? 0) + 34 + 16 + 8
        return measure(title, .headline) * 0.85 <= width - 2 * side
    }
}
