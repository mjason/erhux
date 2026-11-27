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
        case output(Data, consumed: @Sendable () -> Void)
        case inputMethod(InputMethodEvent)
        case takeoverCompleted(detached: UInt16)
        case takeoverFailed(String)
        case sessions(SessionList)
        case operation(RemoteOperation)
        case closed(Int32)
        case failed(Error)
    }

    private static let outputBatchSize = 4_096
    private let queue = DispatchQueue(label: "dev.erhux.connection", qos: .userInitiated)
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
    private var drainingLegacyRead = false
    private var legacyStateError: Error?
    private var deadline: DispatchWorkItem?
    private var nextTakeoverID: UInt32 = 0
    private var pendingTakeover: (id: UInt32, timeout: DispatchWorkItem)?
    private var attached = false
    private var detaching = false
    private var ended = false
    private var negotiatesInputMethod: Bool
    private var sawAttachResponse = false

    init(profile: ServerProfile, token: Data, request: Request, inputMethod: Bool = false,
         report: @escaping @Sendable (Event) -> Void) {
        self.request = request
        self.token = token
        self.report = report

        self.profile = profile
        self.negotiatesInputMethod = inputMethod
    }

    func start() {
        queue.async { [self] in
            startTransport()
        }
    }

    private func startTransport() {
        scheduleTimeout(seconds: 15)
        if #available(macOS 26, iOS 26, *), case .terminal = request {
            startTunnel()
        } else {
            startStream()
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

    func takeOver(_ grid: TerminalGrid) {
        queue.async { [self] in
            guard attached, !detaching, !ended else {
                report(.takeoverFailed(ErhuError.disconnected.localizedDescription))
                return
            }
            guard pendingTakeover == nil else { return }
            nextTakeoverID &+= 1
            let id = nextTakeoverID
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.pendingTakeover?.id == id else { return }
                self.pendingTakeover = nil
                self.report(.takeoverFailed("服务端没有确认接管结果。"))
            }
            pendingTakeover = (id, timeout)
            send(.takeover(id: id, grid: grid))
            queue.asyncAfter(deadline: .now() + .seconds(8), execute: timeout)
        }
    }

    func disconnect() {
        queue.async { [self] in
            guard !detaching, !ended else { return }
            guard attached else { end(.closed(0)); return }
            detaching = true
            pendingTakeover?.timeout.cancel()
            pendingTakeover = nil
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
            guard let self, let stream, self.stream === stream else { return }
            switch state {
            case .ready:
                if let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
                    metadata.keepAlive = .seconds(10)
                }
                switch self.request {
                case .terminal(let name, let grid):
                    self.send(.attach(token: self.token, size: grid, name: name, inputMethod: self.negotiatesInputMethod))
                case .sessions: self.send(ErhuFrame(kind: .listSessions, payload: self.token), finish: true)
                }
                self.receive()
            case .failed(let error):
                self.legacyStreamFailed(error, from: stream)
            case .cancelled:
                self.legacyStreamFailed(ErhuError.disconnected, from: stream)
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
        guard let stream else { return }
        stream.send(content: frame.encoded, contentContext: finish ? .finalMessage : .defaultMessage,
                    isComplete: true, completion: .contentProcessed { [weak self, weak stream] error in
            if let self, let stream, self.stream === stream, let error { self.legacyStreamFailed(error, from: stream) }
        })
    }

    private func receive() {
        guard let stream else { return }
        stream.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self, weak stream] data, _, complete, error in
            guard let self, let stream, self.stream === stream, !self.ended else { return }
            do {
                let frames = try data.map { try self.decoder.append($0) } ?? []
                self.drainingLegacyRead = true
                self.consumeFrames(frames[...]) { [weak self, weak stream] result in
                    guard let self, let stream, self.stream === stream, !self.ended else { return }
                    self.drainingLegacyRead = false
                    do {
                        try result.get()
                        if let error { throw error }
                        if let failure = self.legacyStateError {
                            self.end(.failed(failure))
                        } else if complete {
                            if self.decoder.hasRemainder { throw ErhuError.invalidFrame }
                            self.attachmentStreamEnded(error: self.transportError(ErhuError.disconnected, from: stream))
                        } else {
                            self.receive()
                        }
                    } catch {
                        self.legacyReadFailed(error, from: stream)
                    }
                }
            } catch {
                self.legacyReadFailed(error, from: stream)
            }
        }
    }

    private func legacyStreamFailed(_ error: Error, from stream: NWConnection) {
        let failure = transportError(error, from: stream)
        if drainingLegacyRead {
            legacyStateError = failure
        } else {
            end(.failed(failure))
        }
    }

    private func legacyReadFailed(_ error: Error, from stream: NWConnection) {
        let failure = transportError(error, from: stream)
        if isPeerClose(error) { attachmentStreamEnded(error: failure) }
        else { end(.failed(failure)) }
    }

    private func transportError(_ error: Error, from stream: NWConnection) -> Error {
        let metadata = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
        return metadata?.applicationError.code == TakeoverResult.peerCloseCode ? ErhuError.takenOver : error
    }

    @available(macOS 26, iOS 26, *)
    private func startTunnel() {
        let (writes, writer) = AsyncStream<TunnelWrite>.makeStream()
        outbound = writer
        let profile = self.profile
        let token = self.token
        let request = self.request
        let inputMethod = negotiatesInputMethod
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
            var startedAttach = false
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
                    startedAttach = true
                    try await stream.send(ErhuFrame.attach(token: token, size: grid, name: name, inputMethod: inputMethod).encoded)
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
                            if !frames.isEmpty { try await self?.consumeTunnelFrames(frames) }
                            if message.metadata.endOfStream || message.content.isEmpty {
                                if parser.hasRemainder { throw ErhuError.invalidFrame }
                                throw CleanStreamEnd()
                            }
                        }
                    }
                    defer { tasks.cancelAll() }
                    _ = try await tasks.next()
                }
                throw CleanStreamEnd()
            } catch {
                if let self {
                    let closedBeforeResponse = startedAttach && (error is CleanStreamEnd || self.isPeerClose(error))
                    let takenOver = tunnel.applicationError.code == TakeoverResult.peerCloseCode
                    self.queue.async { [weak self] in
                        if takenOver {
                            self?.end(.failed(ErhuError.takenOver))
                        } else if closedBeforeResponse {
                            self?.attachmentStreamEnded(error: error is CleanStreamEnd ? ErhuError.disconnected : error)
                        } else {
                            self?.end(.failed(error))
                        }
                    }
                }
            }
        }
    }

    private struct CleanStreamEnd: Error {}

    private func isPeerClose(_ error: Error) -> Bool {
        guard let error = error as? NWError, case .posix(let code) = error else { return false }
        return code == .ENOTCONN || code == .ECONNRESET || code == .ECONNABORTED
    }

    private func attachmentStreamEnded(error: Error = ErhuError.disconnected) {
        guard !ended else { return }
        // Code 11 is unknown to old servers. Retry once only after TLS/attach and before any response.
        guard negotiatesInputMethod, !attached, !sawAttachResponse else {
            end(.failed(error))
            return
        }
        negotiatesInputMethod = false
        let oldStream = stream
        stream = nil
        oldStream?.cancel()
        outbound?.finish()
        outbound = nil
        tunnelTask = nil
        decoder = ErhuFrame.Decoder()
        legacyStateError = nil
        startTransport()
    }

    private func consumeTunnelFrames(_ frames: [ErhuFrame]) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                consumeFrames(frames[...]) { continuation.resume(with: $0) }
            }
        }
    }

    /// Wait for each bounded output batch before processing later frames or asking QUIC for more bytes.
    /// The serial connection queue stays free to send input while the main thread parses the batch.
    private func consumeFrames(_ pending: ArraySlice<ErhuFrame>, outputOffset: Int = 0,
                               completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        var frames = pending
        do {
            while !ended, let frame = frames.first {
                if frame.kind == .output, attached, case .terminal = request {
                    let batch = OutputBatch(frames, offset: outputOffset)
                    frames = batch.remaining
                    if batch.bytes.isEmpty { continue }
                    report(.output(batch.bytes, consumed: { [weak self] in
                        guard let self else {
                            completion(.success(()))
                            return
                        }
                        self.queue.async {
                            self.consumeFrames(batch.remaining, outputOffset: batch.offset, completion: completion)
                        }
                    }))
                    return
                }
                try handle(frame)
                frames = frames.dropFirst()
            }
            completion(.success(()))
        } catch {
            completion(.failure(error))
        }
    }

    private struct OutputBatch: Sendable {
        private(set) var bytes = Data()
        private(set) var remaining: ArraySlice<ErhuFrame>
        private(set) var offset: Int

        init(_ frames: ArraySlice<ErhuFrame>, offset: Int) {
            remaining = frames
            self.offset = offset
            while let frame = remaining.first, frame.kind == .output, bytes.count < ErhuConnection.outputBatchSize {
                let available = frame.payload.dropFirst(self.offset)
                let part = available.prefix(ErhuConnection.outputBatchSize - bytes.count)
                if bytes.isEmpty { bytes = part }
                else { bytes.append(part) }
                if part.count == available.count {
                    remaining = remaining.dropFirst()
                    self.offset = 0
                } else {
                    self.offset += part.count
                }
            }
        }
    }

    private func handle(_ frame: ErhuFrame) throws {
        sawAttachResponse = true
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
        case (.terminal, .takeoverResult) where attached:
            let result = try TakeoverResult(payload: frame.payload)
            guard pendingTakeover?.id == result.id else { return }
            pendingTakeover?.timeout.cancel()
            pendingTakeover = nil
            if let error = result.error { report(.takeoverFailed(error)) }
            else { report(.takeoverCompleted(detached: result.detached)) }
        case (.terminal, .inputMethod) where attached && negotiatesInputMethod:
            report(.inputMethod(try InputMethodEvent(payload: frame.payload)))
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
        pendingTakeover?.timeout.cancel()
        outbound?.finish()
        tunnelTask?.cancel()
        stream?.cancel()
        report(event)
    }

    deinit {
        pendingTakeover?.timeout.cancel()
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
