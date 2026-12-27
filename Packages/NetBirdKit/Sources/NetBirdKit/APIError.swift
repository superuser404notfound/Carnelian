public enum APIError: Error, Equatable, Sendable {
    case unreachable
    case certificateRejected
    /// Both as capital pairs with colons, ready to show.
    case certificateChanged(old: String, new: String)
    case unauthorized
    case forbidden
    case notFound
    case unsupportedByServer
    case rejected(message: String)
    case serverFailure(status: Int)
    case unexpectedResponse
    case redirectRefused
    case readOnly
    case outcomeUnknown
}
