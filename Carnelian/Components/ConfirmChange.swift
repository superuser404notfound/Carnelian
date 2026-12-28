import SwiftUI

/// A change the user has to confirm before it is sent.
struct ChangeWarning: Identifiable {
    let id = UUID()
    let title, consequence: LocalizedStringResource
    let selfLockout: LocalizedStringResource?
    let actionTitle: LocalizedStringResource
    let perform: () async -> Void
}

/// Runs a confirmed change once, however often the button is tapped.
@Observable
final class ChangeRun {
    let warning: ChangeWarning
    private(set) var isRunning = false

    init(_ warning: ChangeWarning) {
        self.warning = warning
    }

    /// Returns nil when the change was already started. `isRunning` stays true afterwards, because the
    /// button can still be tapped while the sheet slides away.
    @discardableResult
    func start(then done: @escaping () -> Void) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        isRunning = true
        return Task {
            await warning.perform()
            done()
        }
    }
}

extension View {
    /// A sheet, not an alert, because the consequences do not fit into an alert at large text sizes.
    func confirmChange(item: Binding<ChangeWarning?>) -> some View {
        sheet(item: item) { warning in
            ConfirmChangeSheet(run: ChangeRun(warning)) {
                // The change may have asked for the next confirmation already.
                if item.wrappedValue?.id == warning.id { item.wrappedValue = nil }
            }
        }
    }
}

struct ConfirmChangeSheet: View {
    @State private var run: ChangeRun
    private let close: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(run: ChangeRun, close: @escaping () -> Void) {
        _run = State(initialValue: run)
        self.close = close
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(run.warning.title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(run.warning.consequence)
                if let selfLockout = run.warning.selfLockout {
                    lockoutNotice(selfLockout)
                }
                VStack(spacing: 8) {
                    actionButton
                    cancelButton
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Theme.ink)
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationBackground(Theme.background)
        .interactiveDismissDisabled(run.isRunning)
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
            Text(text)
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
            run.start(then: close)
        } label: {
            HStack(spacing: 10) {
                if run.isRunning {
                    ProgressView()
                        .tint(Theme.onAccent)
                }
                Text(run.warning.actionTitle)
            }
        }
        .buttonStyle(FilledButtonStyle())
        .disabled(run.isRunning)
    }

    private var cancelButton: some View {
        Button(role: .cancel, action: close) {
            Text("Cancel", comment: "Button that closes a confirmation without changing anything.")
                .foregroundStyle(run.isRunning ? Theme.secondaryInk : Theme.accent)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(run.isRunning)
    }
}

private struct ConfirmChangeSample: View {
    @State private var warning: ChangeWarning?

    private var sample: ChangeWarning {
        ChangeWarning(
            title: .sample("Delete peer?"),
            consequence: .sample("nas-basement is in 2 groups used by 3 policies. Other policies may still allow access."),
            selfLockout: .sample("This looks like the device you are using. You may lose access to the server."),
            actionTitle: .sample("Delete peer"),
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
