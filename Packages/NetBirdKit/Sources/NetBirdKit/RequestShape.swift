/// Turns an object as the server shows it into the one a PUT expects.
/// The server resets every field that is left out, so all of them go back, also those the app does not know.
public enum RequestShape: Sendable {
    case peer, group, user, setupKey, policy

    /// A reference without an ID stays as it is. The server refuses it then, while a shorter list would remove a member.
    public func request(from response: JSONValue) -> JSONValue {
        guard var fields = response.object else { return response }
        for field in responseOnly { fields[field] = nil }
        switch self {
        case .peer: break
        case .group:
            fields["peers"] = fields["peers"].map { peers in
                peers.array.map { .array($0.map { peer in peer.id.map(JSONValue.string) ?? peer }) } ?? peers
            }
            fields["resources"] = fields["resources"].map { resources in
                resources.array.map(JSONValue.array) ?? resources
            }
        case .user, .setupKey:
            fields["auto_groups"] = fields["auto_groups"].map { groups in groups.strings.map(Self.once) ?? groups }
        case .policy:
            fields["rules"] = fields["rules"].map { rules in rules.array.map { .array($0.map(Self.rule)) } ?? rules }
        }
        return .object(fields)
    }

    /// Null stays null. The server refuses it, while an empty list would make a rule with nobody in it.
    private static func rule(_ response: JSONValue) -> JSONValue {
        guard var rule = response.object else { return response }
        for (groups, resource) in [("sources", "sourceResource"), ("destinations", "destinationResource")] {
            if (rule[resource] ?? .null) != .null, rule[groups]?.array?.isEmpty == true {
                // The server takes one of the two, and an empty list counts.
                rule[groups] = nil
            } else if case .array(let entries) = rule[groups] {
                rule[groups] = .array(entries.map { entry in entry.id.map(JSONValue.string) ?? entry })
            }
        }
        return .object(rule)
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
            case .user:
                switch field {
                case "role": value.string != nil
                case "auto_groups": value.strings != nil
                case "is_blocked": value.bool != nil
                default: false
                }
            case .setupKey:
                switch field {
                case "auto_groups": value.strings != nil
                // The server takes no revoked key back.
                case "revoked": value.bool == true
                default: false
                }
            // Its fields depend on each other, only a `PolicyDraft` changes them.
            case .policy: false
            }
        }
    }

    /// Whether the answer has everything a PUT needs. Writing without it would reset or remove what is missing.
    func isComplete(_ response: JSONValue) -> Bool {
        switch self {
        case .peer:
            response["name"]?.string != nil
                && ["ssh_enabled", "login_expiration_enabled", "inactivity_expiration_enabled"]
                .allSatisfy { response[$0]?.bool != nil }
        case .group:
            response["name"]?.string != nil
                && Self.peerIDs(ofGroup: response) != nil
                && Self.whole(response["resources"], count: response["resources_count"], Self.resource) != nil
        // No name. Service users and invited people can lack one, and a PUT does not send it.
        case .user:
            response["role"]?.string != nil
                && response["auto_groups"]?.strings != nil
                && response["is_blocked"]?.bool != nil
        case .setupKey:
            response["auto_groups"]?.strings != nil && response["revoked"]?.bool != nil
        case .policy:
            Policy(raw: response).flatMap(PolicyDraft.init) != nil
        }
    }

    /// The server saves an auto group twice when it is sent twice.
    static func once(_ ids: [String]) -> JSONValue {
        var seen: Set<String> = []
        return .array(ids.filter { seen.insert($0).inserted }.map(JSONValue.string))
    }

    /// Nil when the group may have members that the answer does not show.
    static func peerIDs(ofGroup group: JSONValue) -> [String]? {
        whole(group["peers"], count: group["peers_count"], \.id)
    }

    /// The server writes null for an empty list. Only a count of 0 next to it says that nothing is missing.
    private static func whole<T>(_ list: JSONValue?, count: JSONValue?, _ read: (JSONValue) -> T?) -> [T]? {
        guard let list, let entries = list.list(read) else { return nil }
        guard let count = count?.int else { return list == .null ? nil : entries }
        return entries.count >= count ? entries : nil
    }

    private static func resource(_ raw: JSONValue) -> Resource? {
        Resource(raw: raw).flatMap { $0.type == nil ? nil : $0 }
    }

    /// From the schemas `Peer`, `PeerBatch`, `Group`, `User`, `SetupKey` and `Policy` of NetBird 0.86.0.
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
        case .user:
            [
                "id", "email", "name", "status", "last_login", "is_current", "is_service_user", "issued",
                "pending_approval", "idp_id", "permissions", "password",
            ]
        case .setupKey:
            [
                "id", "key", "name", "type", "expires", "valid", "state", "last_used", "used_times", "usage_limit",
                "updated_at", "ephemeral", "allow_extra_dns_labels",
            ]
        case .policy:
            ["id"]
        }
    }
}
