import Foundation
import Observation

struct SavedServer: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var profile = ServerProfile()

    var displayName: String { name.isEmpty ? profile.host : name }
}

@MainActor
@Observable
final class ServerCatalog {
    private static let storageKey = "servers"
    private static let lastServerKey = "lastServer"
    private let defaults: UserDefaults
    private(set) var servers: [SavedServer]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([SavedServer].self, from: data), !saved.isEmpty {
            servers = saved
        } else {
            let legacy = defaults.data(forKey: "serverProfile")
                .flatMap { try? JSONDecoder().decode(ServerProfile.self, from: $0) }
            servers = [SavedServer(profile: legacy ?? ServerProfile())]
            if let data = try? JSONEncoder().encode(servers) {
                defaults.set(data, forKey: Self.storageKey)
            }
        }
    }

    var preferred: SavedServer {
        if let value = defaults.string(forKey: Self.lastServerKey), let id = UUID(uuidString: value),
           let server = server(id) { return server }
        return servers[0]
    }

    func server(_ id: UUID?) -> SavedServer? { servers.first { $0.id == id } }

    func remember(_ id: UUID) { defaults.set(id.uuidString, forKey: Self.lastServerKey) }

    func save(_ server: SavedServer, tokenText: String) throws {
        if servers.contains(where: {
            $0.id != server.id && $0.profile.port == server.profile.port &&
                $0.profile.host.caseInsensitiveCompare(server.profile.host) == .orderedSame
        }) {
            throw ErhuError.server(String(localized: "This server address and port are already saved. Edit the existing server instead."))
        }

        let supplied = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        if supplied.isEmpty {
            guard try server.profile.token() != nil else { throw ErhuError.invalidToken }
        } else {
            try server.profile.saveToken(ServerProfile.decodeToken(supplied))
        }

        var updated = servers
        if let index = updated.firstIndex(where: { $0.id == server.id }) {
            updated[index] = server
        } else {
            updated.append(server)
        }
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.storageKey)
        servers = updated
    }
}
