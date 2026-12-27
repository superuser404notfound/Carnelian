import Foundation
import NetBirdKit

/// What the user's other devices get to see of a server. Never add anything secret here.
nonisolated struct ServerRecord: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var address: ServerAddress
}
