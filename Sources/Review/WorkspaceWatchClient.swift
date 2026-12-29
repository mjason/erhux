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

extension WorkspaceWatchEvent {
    static let rescan = Self(files: true, git: true, overflow: true, paths: [])

    func merging(_ next: Self) -> Self {
        let names = Set(paths).union(next.paths)
        if overflow || next.overflow || names.count > 512 { return .rescan }
        return Self(files: files || next.files, git: git || next.git, overflow: false, paths: Array(names))
    }

    func affects(_ path: String) -> Bool {
        overflow || files && paths.isEmpty || paths.contains { $0 == path || path.hasPrefix($0 + "/") }
    }

    func folders(_ expanded: Set<String>) -> Set<String> {
        let open = expanded.union([""])
        if overflow || files && paths.isEmpty || paths.contains(where: { $0.hasSuffix(".gitignore") }) { return open }
        return Set(paths.map { ($0 as NSString).deletingLastPathComponent }).intersection(open)
    }
}

extension WorkspaceProject {
    @available(macOS 26, iOS 26, *)
    func watch() async {
        let id = UUID()
        updates?.cancel()
        updates = nil
        queued = nil
        watchID = id
        defer {
            if watchID == id {
                watchID = nil
                queued = nil
                updates?.cancel()
                updates = nil
            }
        }
        // Revisit any changes missed while backgrounded or watching a different project.
        var retry = watchedBefore
        watchedBefore = true
        while !Task.isCancelled && id == watchID {
            do {
                if retry { enqueue(.rescan, watch: id) }
                try await WorkspaceWatchClient.watch(remote: active.remote) { [weak self] event in
                    Task { @MainActor in self?.enqueue(event, watch: id) }
                }
            } catch { if Task.isCancelled { return } }
            retry = true
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    private func enqueue(_ event: WorkspaceWatchEvent, watch id: UUID) {
        guard id == watchID else { return }
        queued = queued?.merging(event) ?? event
        guard updates == nil else { return }
        updates = Task { [weak self] in
            defer { if self?.watchID == id { self?.updates = nil } }
            while let self, self.queued != nil && self.watchID == id {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                if self.all.contains(where: { $0.saving || $0.loading }) { continue }
                guard let event = self.queued else { break }
                self.queued = nil
                let first = self.active
                await first.apply(event, listFolders: true)
                for group in self.all where group !== first {
                    guard !Task.isCancelled, id == self.watchID else { return }
                    group.syncTree(from: first)
                    await group.apply(event, listFolders: group.base != first.base)
                }
            }
        }
    }
}
