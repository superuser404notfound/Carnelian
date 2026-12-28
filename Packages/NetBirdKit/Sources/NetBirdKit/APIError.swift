public enum APIError: Error, Equatable, Sendable {
    case unreachable
    case certificateRejected
    /// Both as capital pairs with colons, ready to show.
    case certificateChanged(old: String, new: String)
    /// The server answered that it does not take this login. Only a real answer brings this.
    case unauthorized
    /// The server seems to let nobody in without a certificate of the device. Anybody on the way can bring this
    /// about, so it never says anything about the login or about a change that was sent.
    case clientCertificateRequired
    case forbidden
    case notFound
    case unsupportedByServer
    case rejected(message: String)
    case serverFailure(status: Int)
    case unexpectedResponse
    case redirectRefused
    case readOnly
    case outcomeUnknown
    /// The time for a confirmed change was over, so this request was not sent.
    case deadlinePassed
}
