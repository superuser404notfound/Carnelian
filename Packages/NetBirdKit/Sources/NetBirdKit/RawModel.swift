/// A model that keeps the server's JSON and reads its properties from it.
public protocol RawModel: Identifiable, Sendable {
    /// Fails only without a usable ID.
    init?(raw: JSONValue)
    var raw: JSONValue { get }
    var id: String { get }
}

extension JSONValue {
    var id: String? {
        guard let id = self["id"]?.string, !id.isEmpty else { return nil }
        return id
    }
}

public struct ModelList<M: RawModel>: Sendable {
    public let items: [M]
    /// Entries that could not be read, so a screen can say the list is incomplete.
    public let skipped: Int

    public init(raw: JSONValue) throws(APIError) {
        guard case .array(let entries) = raw else { throw .unexpectedResponse }
        items = entries.compactMap { M(raw: $0) }
        skipped = entries.count - items.count
    }
}
