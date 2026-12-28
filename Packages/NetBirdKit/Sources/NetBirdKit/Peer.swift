import Foundation

public struct GroupReference: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String?
}

public struct Peer: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var name: String? { raw["name"]?.string }
    public var isConnected: Bool? { raw["connected"]?.bool }
    public var lastSeen: Date? { raw["last_seen"]?.date }
    public var lastLogin: Date? { raw["last_login"]?.date }
    public var ip: String? { raw["ip"]?.string }
    public var ipv6: String? { raw["ipv6"]?.string }
    public var connectionIP: String? { raw["connection_ip"]?.string }
    public var dnsLabel: String? { raw["dns_label"]?.string }
    public var extraDNSLabels: [String]? { raw["extra_dns_labels"]?.strings }
    public var os: String? { raw["os"]?.string }
    public var version: String? { raw["version"]?.string }
    public var uiVersion: String? { raw["ui_version"]?.string }
    public var kernelVersion: String? { raw["kernel_version"]?.string }
    public var userID: String? { raw["user_id"]?.string }
    public var countryCode: String? { raw["country_code"]?.string }
    public var cityName: String? { raw["city_name"]?.string }
    public var serialNumber: String? { raw["serial_number"]?.string }
    public var isSSHEnabled: Bool? { raw["ssh_enabled"]?.bool }
    public var isLoginExpired: Bool? { raw["login_expired"]?.bool }
    public var isLoginExpirationEnabled: Bool? { raw["login_expiration_enabled"]?.bool }
    public var isInactivityExpirationEnabled: Bool? { raw["inactivity_expiration_enabled"]?.bool }

    /// False if the server left out something that saving would reset then.
    public var isEditable: Bool { RequestShape.peer.isComplete(raw) }

    public var groups: [GroupReference]? {
        raw["groups"]?.array?.compactMap { group in
            group.id.map { GroupReference(id: $0, name: group["name"]?.string) }
        }
    }
}
