public enum SaveOutcome<M: Sendable>: Sendable {
    case saved(M)
    /// Nothing was sent. Ask the user, then save again with `overwrite` or drop the edit.
    case conflict([FieldConflict])
    /// `current` is what the server had right after, nil when it could not be asked.
    case outcomeUnknown(current: M?)
    /// The server got the change and refused it. It may have taken a part all the same.
    case refused(APIError)
}

public enum CreateOutcome<M: Sendable>: Sendable {
    case created(M)
    /// The server may have made it or not. Trying again could make a second one.
    case outcomeUnknown
}

extension APIClient {
    /// `read` gives nil for an answer that does not have everything it should. An error means that nothing was created.
    func create<M: Sendable>(
        _ path: String,
        body: [String: JSONValue],
        read: (JSONValue) -> M?
    ) async throws(APIError) -> CreateOutcome<M> {
        do {
            let answer = try await write(.post, path, body: .object(body))
            return read(answer).map(CreateOutcome.created) ?? .outcomeUnknown
        } catch {
            switch error {
            // The server can fail after it made the thing.
            case .outcomeUnknown, .serverFailure: return .outcomeUnknown
            default: throw error
            }
        }
    }
}
