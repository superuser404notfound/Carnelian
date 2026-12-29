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
