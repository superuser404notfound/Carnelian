import Foundation

public struct SetupKey: RawModel {
    public let id: String
    /// Without the field `key`.
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id, var fields = raw.object else { return nil }
        // Whoever has the key can join the network. Dropped here, no dump or log can show it.
        fields["key"] = nil
        self.id = id
        self.raw = .object(fields)
    }

    public var name: String? { raw["name"]?.string }
    // Nil when unknown.
    public var autoGroupIDs: [String]? { raw["auto_groups"]?.strings }
    public var isRevoked: Bool? { raw["revoked"]?.bool }
    public var isValid: Bool? { raw["valid"]?.bool }
    public var isEphemeral: Bool? { raw["ephemeral"]?.bool }
    public var allowsExtraDNSLabels: Bool? { raw["allow_extra_dns_labels"]?.bool }
    public var type: String? { raw["type"]?.string }
    /// False for a key that works once.
    public var isReusable: Bool? {
        switch type {
        case "reusable": true
        case "one-off": false
        default: nil
        }
    }
    /// `valid`, `expired`, `revoked` or `overused`. An expired key stays `expired` when it is revoked, see `isRevoked`.
    public var state: String? { raw["state"]?.string }
    /// Nil also for a key that never expires.
    public var expiresAt: Date? { raw["expires"]?.date }
    public var neverExpires: Bool? {
        guard let expires = raw["expires"] else { return nil }
        return expires.isNever ? true : expires.date.map { _ in false }
    }
    /// Nil also for a key that was never used.
    public var lastUsed: Date? { raw["last_used"]?.date }
    public var updatedAt: Date? { raw["updated_at"]?.date }
    /// False if the server left out something that a change needs.
    public var isEditable: Bool { RequestShape.setupKey.isComplete(raw) }
    public var usedTimes: Int? { raw["used_times"]?.int }
    /// See `isUnlimited`, the server stores 0 and even -1.
    public var usageLimit: Int? { raw["usage_limit"]?.int }
    /// The server lets a reusable key be used without end for every limit below 1. Nil when unknown.
    public var isUnlimited: Bool? { usageLimit.flatMap { $0 >= 1 ? false : isReusable } }
}

