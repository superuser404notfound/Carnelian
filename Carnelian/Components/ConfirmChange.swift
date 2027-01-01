import SwiftUI

/// A change the user has to confirm before it is sent. Make a new one for every question: it remembers that it ran or
/// was cancelled, and does nothing a second time.
struct ChangeWarning: Identifiable {
    let id = UUID()
    let title, consequence: LocalizedStringResource
    let selfLockout: LocalizedStringResource?
    let actionTitle: LocalizedStringResource
    let perform: () async -> Void
    let run = ChangeRun()
    /// A second way to answer the same question. Only one of them ever runs.
    var alternative: Alternative?

    struct Alternative {
        let title: LocalizedStringResource
        let perform: () async -> Void
    }
}

/// What has happened to one warning. It belongs to the warning, not to the sheet: a rebuilt view gets a
/// new sheet, which must not run the change a second time.
@Observable
final class ChangeRun {
    private(set) var isRunning = false
    private(set) var isFinished = false
    private var isDismissed = false

    func dismiss() {
        isDismissed = true
    }

    /// Returns nil when the change already started or the user backed out of it.
    func start(_ perform: @escaping () async -> Void, then done: @escaping () -> Void) -> Task<Void, Never>? {
        guard !isRunning, !isDismissed else { return nil }
        isRunning = true
        return Task {
            await perform()
            isFinished = true
            done()
        }
    }
}

/// One presentation of a warning.
@Observable
final class ChangeSheet {
    let warning: ChangeWarning
    /// The sheet is on its way out. It goes back to false when a swipe is let go.
    var isLeaving = false
    private let item: Binding<ChangeWarning?>
    var isRunning: Bool { warning.run.isRunning }

    init(warning: ChangeWarning, item: Binding<ChangeWarning?>) {
        self.warning = warning
        self.item = item
    }

    // The action sits right above Cancel and moves under the finger while the sheet slides down, so a
    // tap can still arrive after the user backed out.
    @discardableResult
    func confirm() -> Task<Void, Never>? { start(warning.perform) }

    @discardableResult
    func confirmAlternative() -> Task<Void, Never>? { warning.alternative.flatMap { start($0.perform) } }

    private func start(_ perform: @escaping () async -> Void) -> Task<Void, Never>? {
        guard !isLeaving, item.wrappedValue?.id == warning.id else { return nil }
        return warning.run.start(perform, then: close)
    }

    func cancel() {
        guard !isRunning else { return }
        warning.run.dismiss()
        close()
    }

    func close() {
        // The change may have asked for the next confirmation already.
        if item.wrappedValue?.id == warning.id { item.wrappedValue = nil }
    }
}

extension Binding where Value == ChangeWarning? {
    /// For `sheet(item:)`, which writes nil when the user swipes the sheet away.
    var dismissingChanges: Binding<ChangeWarning?> {
        Binding {
            wrappedValue
        } set: { new in
            if new == nil { wrappedValue?.run.dismiss() }
            wrappedValue = new
        }
    }
}

/// Reports the start of a dismissal. SwiftUI's `onDisappear` comes only once the sheet is gone.
private struct DismissalObserver: UIViewControllerRepresentable {
    let isLeaving: (Bool) -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller(isLeaving: isLeaving)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private let isLeaving: (Bool) -> Void

        init(isLeaving: @escaping (Bool) -> Void) {
            self.isLeaving = isLeaving
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            isLeaving(false)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // Also called when something covers the sheet, which is not a dismissal.
            let chain = sequence(first: self as UIViewController, next: \.parent)
            if chain.contains(where: \.isBeingDismissed) { isLeaving(true) }
        }
    }
}

extension View {
    /// A sheet, not an alert, because the consequences do not fit into an alert at large text sizes.
    /// `onDismiss` comes once the question is off the screen, so something else can be shown then.
    func confirmChange(item: Binding<ChangeWarning?>, onDismiss: @escaping () -> Void = {}) -> some View {
        sheet(item: item.dismissingChanges, onDismiss: onDismiss) { warning in
            ConfirmChangeSheet(sheet: ChangeSheet(warning: warning, item: item))
        }
    }
}

struct ConfirmChangeSheet: View {
    @State private var sheet: ChangeSheet
    @Environment(\.dynamicTypeSize) private var typeSize
    /// How tall the question is, once it turned out not to fit into half the screen.
    @State private var tallHeight: CGFloat?

    init(sheet: ChangeSheet) {
        _sheet = State(initialValue: sheet)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(plain: sheet.warning.title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(plain: sheet.warning.consequence)
                if let selfLockout = sheet.warning.selfLockout {
                    lockoutNotice(selfLockout)
                }
                VStack(spacing: 8) {
                    actionButton
                    if let alternative = sheet.warning.alternative {
                        PlainButton(alternative.title) { sheet.confirmAlternative() }
                            .disabled(sheet.isRunning)
                    }
                    cancelButton
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Theme.ink)
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        // "Cancel" comes last and has to be in sight without scrolling.
        .onScrollGeometryChange(for: CGFloat?.self) { $0.contentSize.height > $0.containerSize.height ? $0.contentSize.height : nil } action: { _, height in
            if let height { tallHeight = max(height, tallHeight ?? 0) }
        }
        .presentationDetents(detents)
        .presentationBackground(Theme.background)
        .interactiveDismissDisabled(sheet.isRunning)
        .background {
            DismissalObserver { sheet.isLeaving = $0 }
        }
        // A sheet rebuilt during the run has nobody else to close it.
        .onChange(of: sheet.warning.run.isFinished, initial: true) { _, finished in
            if finished { sheet.close() }
        }
    }

    private var detents: Set<PresentationDetent> {
        if typeSize.isAccessibilitySize { return [.large] }
        return tallHeight.map { [.height($0), .large] } ?? [.medium, .large]
    }

    private func lockoutNotice(_ text: LocalizedStringResource) -> some View {
        // Side by side, the symbol would squeeze the text into a narrow column at large sizes.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        return layout {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.accent)
                .accessibilityLabel(Text("Warning", comment: "VoiceOver label of the warning symbol in a confirmation."))
            Text(plain: text)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.soft, in: .rect(cornerRadius: Theme.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.accent, lineWidth: 1.5)
        }
        .accessibilityElement(children: .combine)
    }

    private var actionButton: some View {
        Button(role: .destructive) {
            sheet.confirm()
        } label: {
            HStack(spacing: 10) {
                if sheet.isRunning {
                    ProgressView()
                        .tint(Theme.onAccent)
                }
                Text(plain: sheet.warning.actionTitle)
            }
        }
        .buttonStyle(FilledButtonStyle())
        .disabled(sheet.isRunning)
    }

    private var cancelButton: some View {
        Button(role: .cancel, action: sheet.cancel) {
            Text("Cancel", comment: "Button that closes a confirmation without changing anything.")
                .foregroundStyle(sheet.isRunning ? Theme.secondaryInk : Theme.accent)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(sheet.isRunning)
    }
}

#if DEBUG
private struct ConfirmChangeSample: View {
    @State private var warning: ChangeWarning?

    private var sample: ChangeWarning {
        ChangeWarning(
            title: .previewSample("Delete peer?"),
            consequence: .previewSample("nas-basement is in 2 groups used by 3 policies. Other policies may still allow access."),
            selfLockout: .previewSample("This looks like the device you are using. You may lose access to the server."),
            actionTitle: .previewSample("Delete peer"),
            perform: { try? await Task.sleep(for: .seconds(2)) }
        )
    }

    var body: some View {
        Theme.background
            .ignoresSafeArea()
            .confirmChange(item: $warning)
            .onAppear { warning = sample }
    }
}

#Preview("Light") { ConfirmChangeSample() }
#Preview("Dark") { ConfirmChangeSample().preferredColorScheme(.dark) }
#Preview("Largest text") { ConfirmChangeSample().dynamicTypeSize(.accessibility5) }
#endif
