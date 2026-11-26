import Foundation
import Network
import Security

/// One authenticated request per QUIC connection. All tunnel and stream state lives on queue.
final class ErhuConnection: @unchecked Sendable {
    enum Request {
        case terminal(name: String, grid: TerminalGrid)
        case sessions
    }

    enum Event {
        case attached(client: String)
        case output(Data)
        case sessions(SessionList)
        case operation(RemoteOperation)
        case closed(Int32)
        case failed(Error)
    }

    private let queue = DispatchQueue(label: "dev.erhux.connection")
    private let profile: ServerProfile
    private var stream: NWConnection?
    private var tunnelTask: Task<Void, Never>?
    private var outbound: AsyncStream<TunnelWrite>.Continuation?
    private struct TunnelWrite: Sendable {
        let frame: ErhuFrame
        let finish: Bool
    }
    private let request: Request
    private let token: Data
    private let report: @Sendable (Event) -> Void
    private var decoder = ErhuFrame.Decoder()
    private var deadline: DispatchWorkItem?
    private var attached = false
    private var detaching = false
    private var ended = false

    init(profile: ServerProfile, token: Data, request: Request, report: @escaping @Sendable (Event) -> Void) {
        self.request = request
        self.token = token
        self.report = report

        self.profile = profile
    }

    func start() {
        queue.async { [self] in
            scheduleTimeout(seconds: 15)
            if #available(macOS 26, iOS 26, *), case .terminal = request {
                startTunnel()
            } else {
                startStream()
            }
        }
    }

    func sendInput(_ bytes: Data) {
        queue.async { [self] in
            guard attached, !detaching, !ended else { return }
            for offset in stride(from: 0, to: bytes.count, by: ErhuFrame.maxPayload) {
                let end = min(offset + ErhuFrame.maxPayload, bytes.count)
                send(ErhuFrame(kind: .input, payload: bytes.subdata(in: offset..<end)))
            }
        }
    }

    func resize(_ grid: TerminalGrid) {
        queue.async { [self] in
            guard attached, !detaching, !ended else { return }
            send(ErhuFrame(kind: .resize, payload: grid.encoded))
        }
    }

    func disconnect() {
        queue.async { [self] in
            guard !detaching, !ended else { return }
            guard attached else { end(.closed(0)); return }
            detaching = true
            scheduleTimeout(seconds: 4)
            send(ErhuFrame(kind: .detach), finish: true)
        }
    }

    private func scheduleTimeout(seconds: Int) {
        deadline?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.end(.failed(ErhuError.timeout)) }
        deadline = timeout
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout)
    }

    private func startStream() {
        let options = NWProtocolQUIC.Options(alpn: ["erhu/2"])
        options.initialMaxStreamsBidirectional = 0
        let profile = self.profile
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
            complete(evaluateErhuTrust(trust, profile: profile))
        }, queue)
        let stream = NWConnection(to: profile.quicEndpoint, using: NWParameters(quic: options))
        self.stream = stream
        stream.stateUpdateHandler = { [weak self, weak stream] state in
            guard let self, let stream else { return }
            switch state {
            case .ready:
                if let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
                    metadata.keepAlive = .seconds(10)
                }
                switch self.request {
                case .terminal(let name, let grid): self.send(.attach(token: self.token, size: grid, name: name))
                case .sessions: self.send(ErhuFrame(kind: .listSessions, payload: self.token), finish: true)
                }
                self.receive()
            case .failed(let error):
                self.end(.failed(error))
            case .cancelled:
                self.end(.failed(ErhuError.disconnected))
            default:
                break
            }
        }
        stream.start(queue: queue)
    }

    private func send(_ frame: ErhuFrame, finish: Bool = false) {
        if let outbound {
            outbound.yield(TunnelWrite(frame: frame, finish: finish))
            return
        }
        stream?.send(content: frame.encoded, contentContext: finish ? .finalMessage : .defaultMessage,
                     isComplete: true, completion: .contentProcessed { [weak self] error in
            if let error { self?.end(.failed(error)) }
        })
    }

    private func receive() {
        stream?.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            do {
                if let data {
                    for frame in try self.decoder.append(data) {
                        try self.handle(frame)
                        if self.ended { return }
                    }
                }
                if let error { throw error }
                if complete { throw self.decoder.hasRemainder ? ErhuError.invalidFrame : ErhuError.disconnected }
                self.receive()
            } catch {
                self.end(.failed(error))
            }
        }
    }

    @available(macOS 26, iOS 26, *)
    private func startTunnel() {
        let (writes, writer) = AsyncStream<TunnelWrite>.makeStream()
        outbound = writer
        let profile = self.profile
        let token = self.token
        let request = self.request
        let onOffer: @Sendable (RemoteOperation) -> Void = { [weak self] operation in
            guard let self else { operation.reject(); return }
            self.queue.async { [weak self] in
                guard let self, self.attached, !self.ended, !self.detaching else {
                    operation.reject()
                    return
                }
                self.report(.operation(operation))
            }
        }
        tunnelTask = Task { [weak self] in
            let tunnel = NetworkConnection(to: profile.quicEndpoint) {
                QUIC(alpn: ["erhu/2"]).initialMaxBidirectionalStreams(8).tls.certificateValidator { _, trust in
                    evaluateErhuTrust(trust, profile: profile)
                }
            }
            do {
                try await withThrowingTaskGroup(of: Void.self) { tasks in
                    tasks.addTask {
                        try await tunnel.inboundStreams { stream in
                            guard stream.directionality == .bidirectional else { return }
                            await RemoteOperation.serve(ErhuOperationStream(stream), report: onOffer)
                        }
                    }
                    let stream = try await tunnel.openStream()
                    tunnel.keepalive = .seconds(10)
                    guard case .terminal(let name, let grid) = request else { throw ErhuError.unexpectedFrame }
                    try await stream.send(ErhuFrame.attach(token: token, size: grid, name: name).encoded)
                    tasks.addTask {
                        for await write in writes {
                            try await stream.send(write.frame.encoded, endOfStream: write.finish)
                        }
                    }
                    tasks.addTask { [weak self] in
                        var parser = ErhuFrame.Decoder()
                        while !Task.isCancelled {
                            let message = try await stream.receive(atMost: 32_768)
                            let frames = try parser.append(message.content)
                            if let self {
                                self.queue.async { [weak self] in self?.handleTunnelFrames(frames) }
                            }
                            if message.metadata.endOfStream || message.content.isEmpty {
                                throw parser.hasRemainder ? ErhuError.invalidFrame : ErhuError.disconnected
                            }
                        }
                    }
                    defer { tasks.cancelAll() }
                    _ = try await tasks.next()
                }
            } catch {
                if let self {
                    self.queue.async { [weak self] in self?.end(.failed(error)) }
                }
            }
        }
    }

    private func handleTunnelFrames(_ frames: [ErhuFrame]) {
        do {
            for frame in frames where !ended { try handle(frame) }
        } catch {
            end(.failed(error))
        }
    }

    private func handle(_ frame: ErhuFrame) throws {
        if frame.kind == .error {
            throw ErhuError.server(String(decoding: frame.payload, as: UTF8.self))
        }
        switch (request, frame.kind) {
        case (.sessions, .sessionList):
            end(.sessions(try JSONDecoder().decode(SessionList.self, from: frame.payload)))
        case (.terminal, .ready) where !attached && !frame.payload.isEmpty:
            deadline?.cancel()
            attached = true
            report(.attached(client: String(decoding: frame.payload, as: UTF8.self)))
        case (.terminal, .output) where attached:
            report(.output(frame.payload))
        case (.terminal, .exit) where attached && frame.payload.count == 4:
            let bits = frame.payload.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            end(.closed(Int32(bitPattern: bits)))
        default:
            throw ErhuError.unexpectedFrame
        }
    }

    private func end(_ event: Event) {
        guard !ended else { return }
        ended = true
        deadline?.cancel()
        outbound?.finish()
        tunnelTask?.cancel()
        stream?.cancel()
        report(event)
    }

    deinit {
        outbound?.finish()
        tunnelTask?.cancel()
        stream?.cancel()
    }
}


private extension ServerProfile {
    var quicEndpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port))
    }
}

private func evaluateErhuTrust(_ trust: sec_trust_t, profile: ServerProfile) -> Bool {
    let trust = sec_trust_copy_ref(trust).takeRetainedValue()
    guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, profile.host as CFString)) == errSecSuccess else {
        return false
    }
    let anchors = profile.certificateChain
    if !anchors.isEmpty {
        let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard certificates.count == anchors.count,
              SecTrustSetAnchorCertificates(trust, certificates as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
    }
    return SecTrustEvaluateWithError(trust, nil)
}
