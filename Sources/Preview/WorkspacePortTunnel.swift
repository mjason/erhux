import Foundation
import Network

/// Local loopback TCP proxy backed by `erhu`'s `tunnel_pool` QUIC connection.
/// Forwards arbitrary TCP traffic (HTTP/1.1, POST, Cookie, WebSocket, Vite/Next HMR)
/// to `127.0.0.1:<remotePort>` on the server with zero extra TLS handshakes per request.
@available(macOS 26, iOS 26, *)
final class WorkspacePortTunnel: @unchecked Sendable {
    let remotePort: UInt16
    private let remote: ReviewRemote
    private let queue = DispatchQueue(label: "dev.erhux.port-tunnel")
    private var listener: NWListener?
    private var handledStart = false
    private var tunnel: NetworkConnection<QUIC>?
    private var controlTask: Task<Void, Never>?
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private let lock = NSLock()

    init(remotePort: UInt16, remote: ReviewRemote) {
        self.remotePort = remotePort
        self.remote = remote
    }

    /// Starts the local loopback listener and returns the bound `http://127.0.0.1:<localPort>` URL.
    func start() async throws -> URL {
        let quic = remote.profile.makeTunnel()
        let control = try await ErhuOperationStream(quic.openStream())
        let req = ReviewRemote.Request(
            client: remote.client, op: "tunnel_pool", cwd: remote.root, path: "", base: "HEAD",
            previous: "", original: 0, port: remotePort, dir: nil, destination: nil, overwrite: nil)
        let header = try JSONEncoder().encode(req)
        try await control.send(.workspace, remote.token + header)
        let ack = try await control.next()
        guard ack.kind == .accept else {
            throw ErhuError.unexpectedFrame
        }
        self.tunnel = quic

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener

        let localPort: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.handledStart else { return }
                switch state {
                case .ready:
                    self.handledStart = true
                    if let port = listener.port {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: ErhuError.disconnected)
                    }
                case .failed(let error):
                    self.handledStart = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    self.handledStart = true
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }

        // Keep the control stream open for the lifetime of the tunnel pool.
        controlTask = Task { [weak self] in
            do {
                _ = try await control.next()
            } catch {
                self?.stop()
            }
        }

        guard let url = URL(string: "http://127.0.0.1:\(localPort.rawValue)/") else {
            stop()
            throw ErhuError.invalidProfile
        }
        return url
    }

    func stop() {
        controlTask?.cancel()
        controlTask = nil
        listener?.cancel()
        listener = nil
        tunnel = nil
        lock.lock()
        let tasks = activeTasks.values
        activeTasks.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    deinit {
        stop()
    }

    private func accept(_ connection: NWConnection) {
        guard let quic = tunnel else {
            connection.cancel()
            return
        }
        let id = UUID()
        connection.start(queue: queue)
        let task = Task { [weak self] in
            defer {
                connection.cancel()
                self?.removeTask(id)
            }
            do {
                let stream = try await quic.openStream()
                try await Self.pipe(local: connection, quic: stream)
            } catch {
                // Connection closed or remote stream reset.
            }
        }
        lock.lock()
        activeTasks[id] = task
        lock.unlock()
    }

    private func removeTask(_ id: UUID) {
        lock.lock()
        activeTasks.removeValue(forKey: id)
        lock.unlock()
    }

    private static func pipe(local: NWConnection, quic: QUIC.Stream<QUICStream>) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    try Task.checkCancellation()
                    let chunk = try await receiveChunk(from: local)
                    if chunk.isEmpty {
                        try await quic.send(Data(), endOfStream: true)
                        return
                    }
                    try await quic.send(chunk, endOfStream: false)
                }
            }
            group.addTask {
                while true {
                    try Task.checkCancellation()
                    let message = try await quic.receive(atMost: 32_768)
                    if !message.content.isEmpty {
                        try await sendChunk(message.content, to: local)
                    }
                    if message.metadata.endOfStream || message.content.isEmpty {
                        try? await sendFinal(to: local)
                        return
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private static func receiveChunk(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private static func sendChunk(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func sendFinal(to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}
