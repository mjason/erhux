import Foundation

/// Event pushed by `erhu`'s `Workspace { op: "watch" }` stream when workspace files or `.git` state change.
struct WorkspaceWatchEvent: Decodable, Equatable, Sendable {
    let files: Bool
    let git: Bool
    let overflow: Bool
    let paths: [String]
}

/// Long-lived client for `Workspace { op: "watch" }` so open file trees and side-by-side diffs
/// refresh automatically without polling.
@available(macOS 26, iOS 26, *)
enum WorkspaceWatchClient {
    static func watch(
        remote: ReviewRemote,
        onEvent: @escaping @Sendable (WorkspaceWatchEvent) -> Void
    ) async throws {
        let tunnel = remote.profile.makeTunnel()
        defer { withExtendedLifetime(tunnel) {} }
        let stream = try await ErhuOperationStream(tunnel.openStream())
        let req = ReviewRemote.Request(
            client: remote.client, op: "watch", cwd: remote.root, path: "", base: "HEAD",
            previous: "", original: 0, port: 0, dir: nil, destination: nil, overwrite: nil)
        let header = try JSONEncoder().encode(req)
        try await stream.send(.workspace, remote.token + header)
        let ack = try await stream.next()
        guard ack.kind == .accept else { throw ErhuError.unexpectedFrame }

        // Keep the idle watch connection alive past the server's 30s QUIC idle timeout.
        let heartbeat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                if (try? await stream.send(.data, Data([0]))) == nil { return }
            }
        }
        defer { heartbeat.cancel() }

        while !Task.isCancelled {
            let frame = try await stream.next()
            switch frame.kind {
            case .data:
                if let event = try? JSONDecoder().decode(WorkspaceWatchEvent.self, from: frame.payload) {
                    onEvent(event)
                }
            case .done:
                return
            case .error:
                throw ErhuError.server(String(decoding: frame.payload, as: UTF8.self))
            default:
                throw ErhuError.unexpectedFrame
            }
        }
    }
}
