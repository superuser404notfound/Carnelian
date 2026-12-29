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

    private init(items: [M], skipped: Int) {
        self.items = items
        self.skipped = skipped
    }

    /// In place of an entry with the same ID.
    public func with(_ item: M) -> Self {
        Self(items: items.filter { $0.id != item.id } + [item], skipped: skipped)
    }

    public func without(_ ids: Set<String>) -> Self {
        Self(items: items.filter { !ids.contains($0.id) }, skipped: skipped)
    }
}
