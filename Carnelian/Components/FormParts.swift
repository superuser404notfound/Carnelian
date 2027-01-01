import SwiftUI

extension View {
    /// Without it, large text scrolls through behind the button in the bar.
    func solidTopBar() -> some View {
        toolbarBackground(Theme.background, for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
    }
}

/// The title of a page or a step.
struct Heading: View {
    let text: LocalizedStringResource

    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        Text(plain: text)
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
    }
}

/// A text field in a box, with its label above.
struct Field<Content: View>: View {
    let label: LocalizedStringResource
    let content: Content
    @FocusState private var isFocused: Bool

    init(_ label: LocalizedStringResource, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(plain: label)
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
                // The field says the same.
                .accessibilityHidden(true)
            content
                // A field with a prompt of its own does not tell VoiceOver its label.
                .accessibilityLabel(Text(plain: label))
                .focused($isFocused)
                .padding(14)
                .frame(minHeight: 44)
                // The field alone takes taps only on its line of text.
                .contentShape(.rect)
                .onTapGesture { isFocused = true }
                .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
                .overlay { RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.separator) }
        }
    }
}

/// A quiet text below a part of a form.
struct FormExplanation: View {
    let text: LocalizedStringResource

    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }
}

/// A value below its heading, inside a card.
struct Detail<Content: View>: View {
    let heading: LocalizedStringResource
    let content: Content

    init(_ heading: LocalizedStringResource, @ViewBuilder content: () -> Content) {
        self.heading = heading
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(plain: heading)
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
            content
        }
        .padding(14)
        .accessibilityElement(children: .combine)
    }
}

/// The filled button for something that takes a moment.
struct WorkButton: View {
    let title: LocalizedStringResource
    let isWorking: Bool
    let action: () async -> Void

    init(_ title: LocalizedStringResource, isWorking: Bool = false, action: @escaping () async -> Void) {
        self.title = title
        self.isWorking = isWorking
        self.action = action
    }

    var body: some View {
        Button {
            Task { await action() }
        } label: {
            HStack(spacing: 10) {
                if isWorking {
                    ProgressView()
                        .tint(Theme.onAccent)
                }
                Text(plain: title)
            }
        }
        .buttonStyle(FilledButtonStyle())
        .disabled(isWorking)
        .padding(.top, 8)
    }
}

/// Text over the whole width of a card row, with at least 44 points to tap.
struct RowLabel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .multilineTextAlignment(.leading)
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
    }
}

/// A row that leads to another page.
struct NavigationRow: View {
    var symbol: String?
    let title: Text
    var subtitle: Text?
    var detail: Text?
    /// For a text of several words. A number has to stay on one line, or "12" reads as a 1 and a 2.
    var detailCanWrap = false
    var isSelected = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        RowLabel {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize { icon }
                // Side by side, a large text would leave no room for the other one.
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                layout {
                    // Beside a large text it left so little room in an iPad's menu that "Peers" broke in two.
                    if typeSize.isAccessibilitySize { icon }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                            .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
                        subtitle?
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    // The title takes what it needs and the detail gets the rest. Half each left no room for "2 von 2 online" on an iPad.
                    .layoutPriority(1)
                    detail?
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(detailCanWrap ? nil : 1)
                        .fixedSize(horizontal: !detailCanWrap, vertical: false)
                        .frame(maxWidth: .infinity, alignment: typeSize.isAccessibilitySize ? .leading : .trailing)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .accessibilityHidden(true)
            }
        }
        .background(isSelected ? Theme.soft : .clear)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        if let symbol {
            Image(systemName: symbol)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(Theme.accent)
                .frame(minWidth: 26)
                .accessibilityHidden(true)
        }
    }
}

/// A row that does something right here.
struct ActionRow: View {
    let title: LocalizedStringResource
    let action: () -> Void

    init(_ title: LocalizedStringResource, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            RowLabel {
                Text(plain: title)
                    .foregroundStyle(Theme.accent)
            }
        }
        .buttonStyle(.plain)
    }
}

struct RowSeparator: View {
    var body: some View { Theme.separator.frame(height: 1) }
}

/// One of several answers, with a mark on the chosen one.
struct ChoiceRow<Content: View>: View {
    let isChosen: Bool
    let choose: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        Button(action: choose) {
            RowLabel {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isChosen ? Theme.accent : Theme.secondaryInk)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) { content }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// The value of the user and the one that somebody else saved meanwhile.
struct ConflictSection: View {
    let title: LocalizedStringResource
    var mineTitle = LocalizedStringResource("Your value", comment: "Above one of two values to choose from.")
    let mine, theirs: Text
    /// Nil until the user has picked.
    let keepsMine: Bool?
    let choose: (Bool) -> Void

    static let advice = LocalizedStringResource("Choose which value to keep, then save again.", comment: "Text of a notice. Two people edited the same peer, user or group.")

    var body: some View {
        SettingsSection(title: title) {
            Card {
                choice(true, mineTitle, mine)
                RowSeparator()
                choice(false, LocalizedStringResource("Now on the server", comment: "Above one of two values to choose from."), theirs)
            }
        }
    }

    private func choice(_ isMine: Bool, _ label: LocalizedStringResource, _ value: Text) -> some View {
        ChoiceRow(isChosen: keepsMine == isMine) { choose(isMine) } content: {
            Text(plain: label)
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
            value
        }
    }
}

/// A heading, a card and a note below it.
struct SettingsSection<Content: View>: View {
    let title: LocalizedStringResource
    var note: LocalizedStringResource?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(plain: title)
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
                .padding(.horizontal, 14)
                .accessibilityAddTraits(.isHeader)
            content
            if let note {
                Text(plain: note)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryInk)
                    .padding(.horizontal, 14)
            }
        }
    }
}

/// A page with fields. What went wrong stands at its top, and "Save" can be tapped from anywhere on it.
struct FormPage<Content: View>: View {
    /// Counts the notices, because the same one can come up again.
    let noticeCount: Int
    @ViewBuilder var content: Content
    @State private var position = ScrollPosition()

    var body: some View {
        Page(spacing: 24) { content }
            .scrollPosition($position)
            .onChange(of: noticeCount) { withAnimation { position.scrollTo(edge: .top) } }
    }
}

/// A column of text and cards that scrolls and stays readable on a wide screen.
struct Page<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) { content }
                .foregroundStyle(Theme.ink)
                .padding(24)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}
