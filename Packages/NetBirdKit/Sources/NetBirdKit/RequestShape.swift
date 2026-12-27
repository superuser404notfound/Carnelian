/// Turns an object as the server shows it into the one a PUT expects.
/// The server resets every field that is left out, so all of them go back, also those the app does not know.
public enum RequestShape: Sendable {
    case peer, group

    /// A reference without an ID stays as it is. The server refuses it then, while a shorter list would remove a member.
    public func request(from response: JSONValue) -> JSONValue {
        guard var fields = response.object else { return response }
        for field in responseOnly { fields[field] = nil }
        if self == .group {
            fields["peers"] = fields["peers"].map { peers in
                peers.array.map { .array($0.map { peer in peer.id.map(JSONValue.string) ?? peer }) } ?? peers
            }
            fields["resources"] = fields["resources"].map { resources in
                resources.array.map(JSONValue.array) ?? resources
            }
        }
        return .object(fields)
    }

    /// Whether every edit is for a field the user may change and has a type the server does not read as "reset".
    func accepts(_ edits: [String: JSONValue]) -> Bool {
        edits.allSatisfy { field, value in
            switch self {
            case .peer:
                switch field {
                case "name", "ip", "ipv6": value.string != nil
                case "ssh_enabled", "login_expiration_enabled", "inactivity_expiration_enabled": value.bool != nil
                default: false
                }
            case .group:
                switch field {
                case "name": value.string != nil
                case "peers": value.strings != nil
                case "resources": value.list(Self.resource) != nil
                default: false
                }
            }
        }
    }

    /// Whether the answer has everything a PUT needs. Writing without it would reset or remove what is missing.
    func isComplete(_ response: JSONValue) -> Bool {
        guard response["name"]?.string != nil else { return false }
        switch self {
        case .peer:
            return ["ssh_enabled", "login_expiration_enabled", "inactivity_expiration_enabled"]
                .allSatisfy { response[$0]?.bool != nil }
        case .group:
            guard let peers = response["peers"]?.list(\.id),
                  let resources = response["resources"]?.list(Self.resource)
            else { return false }
            // A higher count means the server holds members it did not show.
            return peers.count >= response["peers_count"]?.int ?? 0
                && resources.count >= response["resources_count"]?.int ?? 0
        }
    }

    private static func resource(_ raw: JSONValue) -> Resource? {
        Resource(raw: raw).flatMap { $0.type == nil ? nil : $0 }
    }

    /// From the schemas `Peer`, `PeerBatch` and `Group` of NetBird 0.86.0.
    private var responseOnly: [String] {
        switch self {
        case .peer:
            [
                "id", "created_at", "network_addresses", "connection_ip", "connected", "last_seen", "os",
                "kernel_version", "geoname_id", "version", "groups", "user_id", "hostname", "ui_version",
                "dns_label", "login_expired", "last_login", "disapproval_reason", "country_code", "city_name",
                "serial_number", "extra_dns_labels", "ephemeral", "local_flags", "accessible_peers_count",
                // Part of the request, but sending it resets the peer's status on the server.
                "approval_required",
            ]
        case .group:
            ["id", "peers_count", "resources_count", "issued"]
        }
    }
}
