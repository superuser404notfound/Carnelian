public enum SaveOutcome<M: Sendable>: Sendable {
    case saved(M)
    /// Nothing was sent. Ask the user, then drop the edit or save again with the own values, how is up to the `save`.
    /// After `PolicyRepository.setEnabled` load the policy again and show it, there is nothing to overwrite.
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

    /// `shows` tells whether the server has the change, `look` loads the object again. An error means that nothing was
    /// changed.
    /// `isUntouched` tells after a 500 without the change whether everything is as before, so a refusal, or unknown.
    /// Users and setup keys always say true on purpose: `shows` looks only at their own change there, and their screens
    /// look again after a refusal and tell what arrived, but not after an unknown outcome.
    func put<M: RawModel>(
        _ path: String,
        id: String,
        body: JSONValue,
        shows: (M) -> Bool,
        isUntouched: (M) -> Bool,
        look: () async throws(APIError) -> M
    ) async throws(APIError) -> SaveOutcome<M> {
        do {
            let answer = try await write(.put, path, body: body)
            if let saved = M(raw: answer), saved.id == id, shows(saved) { return .saved(saved) }
        } catch {
            switch error {
            case .outcomeUnknown: break
            case .rejected: return .refused(error)
            // The server builds its answer after saving, so it can fail with the change already made.
            case .serverFailure:
                guard let current = try? await look() else { return .outcomeUnknown(current: nil) }
                if shows(current) { return .saved(current) }
                return isUntouched(current) ? .refused(error) : .outcomeUnknown(current: current)
            default: throw error
            }
        }
        return .outcomeUnknown(current: try? await look())
    }

    /// The server takes All and unknown IDs for new users and invites, only a later change is refused then. A setup key
    /// with one is refused at once. An ID that is not in the list could be All too, so it does not pass.
    func checkedAutoGroups(_ ids: [String]) async throws(APIError) -> JSONValue {
        guard !isReadOnly else { throw .readOnly }
        guard !ids.isEmpty else { return .array([]) }
        let groups = try ModelList<NetBirdGroup>(raw: await get("/api/groups")).items
        let allowed = Set(groups.filter { $0.name != nil && !$0.isAll }.map(\.id))
        guard allowed.isSuperset(of: ids) else { throw .unexpectedResponse }
        return RequestShape.once(ids)
    }
}
