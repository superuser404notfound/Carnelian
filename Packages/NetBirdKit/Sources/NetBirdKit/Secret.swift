/// A token, the token of an invite link or a password.
/// Hides itself from descriptions and mirrors, like `Credential`.
public struct Secret: Sendable {
    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    /// Nil for a missing or empty field.
    init?(_ raw: JSONValue?) {
        guard let text = raw?.string, !text.isEmpty else { return nil }
        self.text = text
    }
}

extension Secret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "Secret(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// NetBird 0.86.0 holds these when an invite is accepted, but takes any text when a user changes the own password.
public enum PasswordRule: CaseIterable, Sendable {
    /// At least 8 characters.
    case length
    case digit, capital, special

    /// Empty for a password that is good enough.
    public static func broken(by password: Secret) -> [PasswordRule] {
        allCases.filter { !$0.holds(for: password.text) }
    }

    private func holds(for text: String) -> Bool {
        switch self {
        case .length: text.count >= 8
        case .digit: text.unicodeScalars.contains { $0.properties.generalCategory == .decimalNumber }
        case .capital: text.unicodeScalars.contains { $0.properties.generalCategory == .uppercaseLetter }
        // A space counts, as it does on the server.
        case .special: text.contains { !$0.isLetter && !$0.isNumber }
        }
    }
}
