import Foundation
import NetBirdKit

/// The link of an invite. The server sends only the token, the page behind the link belongs to the dashboard.
enum InviteLink {
    /// For a new invite, unless the user picks another number, and for every renewed one.
    static let defaultDays = 3

    static func url(token: Secret, dashboard: ServerAddress) -> URL {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        // `queryItems` would leave a plus sign alone, and the dashboard reads that as a space.
        let query = "token=" + (token.text.addingPercentEncoding(withAllowedCharacters: plain) ?? "")
        return dashboard.url(path: "/invite").appending(percentEncodedQuery: query)
    }
}

private extension URL {
    func appending(percentEncodedQuery query: String) -> URL {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = query
        guard let url = components?.url else { preconditionFailure("A checked address with an escaped query always makes a URL") }
        return url
    }
}
