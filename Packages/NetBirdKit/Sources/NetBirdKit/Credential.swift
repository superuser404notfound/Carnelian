public enum Credential: Sendable {
    case token(String)
    case bearer(String)

    var authorization: String {
        switch self {
        case .token(let value): "Token \(value)"
        case .bearer(let value): "Bearer \(value)"
        }
    }
}

// Without these, printing or dumping a credential writes out the secret.
extension Credential: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "Credential(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Asked before every request, because a browser login renews its token while the client lives on.
public protocol CredentialProviding: Sendable {
    func credential() async throws(APIError) -> Credential
}

extension Credential: CredentialProviding {
    public func credential() async throws(APIError) -> Credential { self }
}
