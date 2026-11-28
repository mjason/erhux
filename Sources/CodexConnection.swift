import Foundation
import Network
import Security

typealias CodexObject = [String: Any]

struct CodexRPCError: LocalizedError {
    let code: String
    let message: String

    var errorDescription: String? { message }
}

struct CodexJSONLines {
    static let limit = 8 * 1024 * 1024
    private var line = Data()
    var hasRemainder: Bool { !line.isEmpty }

    mutating func append(_ data: Data) throws -> [CodexObject] {
        var remaining = data[...]
        var messages: [CodexObject] = []
        while !remaining.isEmpty {
            let newline = remaining.firstIndex(of: 10)
            let fragment = remaining.prefix(upTo: newline ?? remaining.endIndex)
            guard fragment.count <= Self.limit - line.count else { throw ErhuError.invalidFrame }
            line.append(contentsOf: fragment)
            guard let newline else { break }
            guard let message = try JSONSerialization.jsonObject(with: line) as? CodexObject else {
                throw ErhuError.invalidFrame
            }
            messages.append(message)
            line.removeAll(keepingCapacity: true)
            remaining = remaining.suffix(from: remaining.index(after: newline))
        }
        return messages
    }

    static func encode(_ message: CodexObject) throws -> Data {
        var line = try JSONSerialization.data(withJSONObject: message)
        guard line.count <= limit else { throw ErhuError.invalidFrame }
        line.append(10)
        var wire = Data()
        for offset in stride(from: 0, to: line.count, by: ErhuFrame.maxPayload) {
            let end = min(offset + ErhuFrame.maxPayload, line.count)
            wire.append(ErhuFrame(kind: .codexData, payload: Data(line[offset..<end])).encoded)
        }
        return wire
    }
}

/// A separate, single-stream QUIC connection with the same TLS policy as the terminal.
@MainActor
final class CodexConnection {
    private let stream: NWConnection
    private let token: Data
    private let onReady: () -> Void
    private let onEvent: (CodexObject) -> Void
    private let onClose: (Error) -> Void
    private var ready = false
    private var closed = false
    private var deadline: Task<Void, Never>?
    private var decoder = ErhuFrame.Decoder()
    private var lines = CodexJSONLines()
    private var nextID: UInt64 = 0
    private struct PendingRequest {
        let completion: (Result<CodexObject, Error>) -> Void
        let timeout: Task<Void, Never>
    }

    private var pending: [UInt64: PendingRequest] = [:]

    init(profile: ServerProfile, token: Data, onReady: @escaping () -> Void,
         onEvent: @escaping (CodexObject) -> Void, onClose: @escaping (Error) -> Void) {
        self.token = token
        self.onReady = onReady
        self.onEvent = onEvent
        self.onClose = onClose

        let options = NWProtocolQUIC.Options(alpn: ["erhu/2"])
        options.initialMaxStreamsBidirectional = 0
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
            complete(evaluateErhuTrust(trust, profile: profile))
        }, .main)
        stream = NWConnection(to: profile.quicEndpoint, using: NWParameters(quic: options))
    }

    func start() {
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.fail(ErhuError.timeout)
        }
        stream.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.handle(state) }
        }
        stream.start(queue: .main)
    }

    func request(_ method: String, params: CodexObject = [:],
                 completion: @escaping (Result<CodexObject, Error>) -> Void) {
        guard ready, !closed else { completion(.failure(ErhuError.disconnected)); return }
        nextID += 1
        do {
            let data = try CodexJSONLines.encode(["id": nextID, "method": method, "params": params])
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                guard !Task.isCancelled else { return }
                self?.fail(ErhuError.timeout)
            }
            pending[nextID] = PendingRequest(completion: completion, timeout: timeout)
            send(data)
        } catch {
            completion(.failure(error))
        }
    }

    func close() {
        guard !closed else { return }
        let canDetach = ready
        invalidate()
        if canDetach {
            let stream = self.stream
            stream.send(content: ErhuFrame(kind: .detach).encoded, contentContext: .finalMessage,
                        isComplete: true, completion: .contentProcessed { _ in stream.cancel() })
        } else {
            stream.cancel()
        }
    }

    private func handle(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
            metadata?.keepAlive = .seconds(10)
            send(ErhuFrame(kind: .codexOpen, payload: token).encoded)
            receive()
        case .failed(let error): fail(error)
        case .cancelled: fail(ErhuError.disconnected)
        default: break
        }
    }

    private func send(_ data: Data) {
        stream.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error else { return }
            MainActor.assumeIsolated { self?.fail(error) }
        })
    }

    private func receive() {
        stream.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                self?.consume(data, complete: complete, error: error)
            }
        }
    }

    private func consume(_ data: Data?, complete: Bool, error: Error?) {
        guard !closed else { return }
        do {
            if let data {
                for frame in try decoder.append(data) {
                    guard !closed else { return }
                    switch frame.kind {
                    case .ready where !ready && frame.payload.isEmpty:
                        ready = true
                        deadline?.cancel()
                        onReady()
                    case .error:
                        throw ErhuError.server(String(decoding: frame.payload, as: UTF8.self))
                    case .codexData where ready:
                        for message in try lines.append(frame.payload) where !closed { dispatch(message) }
                    default: throw ErhuError.unexpectedFrame
                    }
                }
            }
            if let error { throw error }
            if complete {
                guard !decoder.hasRemainder, !lines.hasRemainder else { throw ErhuError.invalidFrame }
                throw ErhuError.disconnected
            }
            if !closed { receive() }
        } catch {
            fail(error)
        }
    }

    private func dispatch(_ message: CodexObject) {
        if message["method"] is String {
            onEvent(message)
        } else if let id = message["id"] as? UInt64, let request = pending.removeValue(forKey: id) {
            request.timeout.cancel()
            if let error = message["error"] as? CodexObject {
                request.completion(.failure(CodexRPCError(code: error["code"] as? String ?? "",
                                                 message: error["message"] as? String ?? "Codex 请求失败。")))
            } else if let result = message["result"] as? CodexObject {
                request.completion(.success(result))
            } else {
                request.completion(.failure(ErhuError.invalidFrame))
            }
        }
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        invalidate()
        stream.cancel()
        onClose(error)
    }

    private func invalidate() {
        closed = true
        deadline?.cancel()
        stream.stateUpdateHandler = nil
        for request in pending.values { request.timeout.cancel() }
        pending.removeAll()
    }
}
