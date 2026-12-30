import Foundation
import NetBirdKit

/// A personal access token as the server lists it. The server never shows its secret again.
nonisolated struct TokenSummary: Identifiable, Equatable {
    let id: String
    let name: String
    let expiresAt: Date?
    let lastUsed: Date?

    /// The one used last comes first. Entries that cannot be read are left out.
    static func list(_ raw: JSONValue) -> [TokenSummary] {
        guard case .array(let entries) = raw else { return [] }
        return entries.compactMap { entry -> TokenSummary? in
            guard let id = entry["id"]?.text, !id.isEmpty else { return nil }
            return TokenSummary(
                id: id, name: entry["name"]?.text ?? "", expiresAt: entry["expiration_date"]?.time, lastUsed: entry["last_used"]?.time
            )
        }.sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }
    }
}

enum TokenIssueError: Error, Equatable {
    /// The server takes 1 to 365. Nothing was sent.
    case daysOutOfRange
    /// No token is left on the server.
    case refused(APIError)
    /// No answer came back, so there may be a token with this name.
    case mayExist(name: String)
    /// The server created it, but the time was over before it could be tried or deleted.
    case tooLate(name: String)
    /// The new token did not work and could not be deleted either.
    case leftBehind(name: String)
}

/// Creates one access token for the app itself.
struct TokenIssuer {
    static let allowedDays = 1...365

    let transport: any HTTPTransport
    var deadline = WriteDeadline.none
    /// Told whose login it is, before anything is made for them.
    var foundUser: (User.ID) -> Void = { _ in }
    /// Says nothing about the device or its owner, because everybody who manages the account can read it.
    let name = "Carnelian " + String((0..<6).map { _ in "abcdefghijkmnpqrstuvwxyz23456789".randomElement()! })

    /// The answer is a login that has worked once.
    func createToken(with login: Credential, days: Int, address: ServerAddress) async throws(TokenIssueError) -> StoredLogin {
        guard Self.allowedDays.contains(days) else { throw .daysOutOfRange }

        let answer: JSONValue
        do throws(APIError) {
            let client = client(login, address)
            let path = try await tokensPath(client)
            answer = try await client.write(.post, path, body: .object(["name": .string(name), "expires_in": .int(Int64(days))]))
        } catch .outcomeUnknown {
            throw .mayExist(name: name)
        } catch {
            throw .refused(error)
        }
        guard let secret = answer["plain_token"]?.text, !secret.isEmpty,
              let id = answer["personal_access_token"]?["id"]?.text, !id.isEmpty
        else { throw .mayExist(name: name) }
        let created = StoredLogin(secret: secret, tokenID: id, expiresAt: answer["personal_access_token"]?["expiration_date"]?.time)

        do throws(APIError) {
            _ = try await tokensPath(client(.token(secret), address))
        } catch .deadlinePassed {
            // Nothing may go out any more, also not to delete it.
            throw .tooLate(name: name)
        } catch let problem {
            // The new token has just failed, the browser login has just worked.
            var isAnswerLost = false
            for login in [login, .token(secret)] {
                do throws(APIError) {
                    try await deleteToken(id, with: login, address: address)
                } catch .outcomeUnknown {
                    isAnswerLost = true
                    continue
                } catch .unauthorized where isAnswerLost && problem != .unauthorized {
                    // The deletion without an answer did work.
                } catch {
                    continue
                }
                throw .refused(problem)
            }
            throw .leftBehind(name: name)
        }
        return created
    }

    /// Deletes a token the app created, with the token itself. Does nothing for a pasted one, others may use it too.
    func deleteOwnToken(_ login: StoredLogin, address: ServerAddress) async throws(APIError) {
        guard let id = login.tokenID else { return }
        try await deleteToken(id, with: .token(login.secret), address: address)
    }

    func deleteToken(_ id: String, with login: Credential, address: ServerAddress) async throws(APIError) {
        let client = client(login, address)
        _ = try await client.write(.delete, "\(try await tokensPath(client))/\(APIClient.pathComponent(id))", body: nil)
    }

    private func client(_ login: Credential, _ address: ServerAddress) -> APIClient {
        APIClient(address: address, credential: login, isReadOnly: false, transport: transport).limited(by: deadline)
    }

    /// Of the user this login belongs to.
    private func tokensPath(_ client: APIClient) async throws(APIError) -> String {
        guard let user = CurrentUser(raw: try await client.get("/api/users/current")) else { throw .unexpectedResponse }
        foundUser(user.id)
        return "/api/users/\(APIClient.pathComponent(user.id))/tokens"
    }
}
