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
        case attached(client: String, resumeID: Data?, capabilities: ErhuCapabilities)
        case metrics(UInt32, HostMetrics?)
        case output(Data, consumed: @Sendable () -> Void)
        case inputMethod(InputMethodEvent)
        case nativeStatus(NativeStatusSnapshot?)
        case spcFailed
        case selectingTab(UInt64?)
        case tabSelectionFailed(String)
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
    private var tunnelAttempt = UUID()
    private var outbound: AsyncStream<TunnelWrite>.Continuation?
    private struct TunnelWrite: Sendable {
        let frame: ErhuFrame
        let finish: Bool
    }
    private let request: Request
    private let token: Data
    func reviewRemote(directory: String, client: String) -> ReviewRemote {
        ReviewRemote(profile: profile, token: token, root: directory, client: client)
    }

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
    private var requestsNativeStatus: Bool
    private var requestsResume = false
    private let resumeID: Data?
    private var usesCapabilities: Bool { requestsNativeStatus || requestsResume }
    private var enabledCapabilities: ErhuCapabilities = []
    private var nativeStatusEnabled: Bool { enabledCapabilities.usesExternalStatus }
    private var nativeSPCEnabled: Bool { nativeStatusEnabled && enabledCapabilities.contains(.nativeSPC) }
    private var nativeMetricsEnabled: Bool { nativeStatusEnabled && enabledCapabilities.contains(.nativeMetrics) }
    private var lastSentGrid: TerminalGrid?
    private var pendingSPC: Set<UInt32> = []
    private var statusChannelClosed = false
    private var statusWriter: AsyncStream<ErhuFrame>.Continuation?
    private var statusSnapshot: NativeStatusSnapshot?
    typealias Delivery = @MainActor @Sendable (Bool) -> Void
    private var pendingInput: (id: UInt32, reply: Delivery)?
    private var pendingMutation: UInt32?
    private var nextStatusRequestID: UInt32 = 0
    private var pendingTabRequest: UInt32?
    private var sawAttachResponse = false

    init(profile: ServerProfile, token: Data, request: Request, inputMethod: Bool = false, resumeID: Data? = nil,
         report: @escaping @Sendable (Event) -> Void) {
        self.request = request
        self.resumeID = resumeID
        #if os(iOS)
        if case .terminal = request { requestsResume = true }
        #endif
        self.token = token
        self.report = report

        self.profile = profile
        self.negotiatesInputMethod = inputMethod
        if #available(macOS 26, iOS 26, *), case .terminal = request {
            self.requestsNativeStatus = true
        } else {
            self.requestsNativeStatus = false
        }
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

    private func terminalAttach(name: String, grid: TerminalGrid) -> ErhuFrame {
        guard usesCapabilities || resumeID != nil else {
            return .attach(token: token, size: grid, name: name, inputMethod: negotiatesInputMethod)
        }
        var capabilities: ErhuCapabilities = []
        if requestsNativeStatus { capabilities.formUnion(.nativeUI) }
        if requestsResume || resumeID != nil { capabilities.insert(.sessionResume) }
        if negotiatesInputMethod { capabilities.insert(.inputMethod) }
        return .attach(token: token, size: grid, name: name, capabilities: capabilities, resumeID: resumeID)
    }

    func sendInput(_ bytes: Data, accepted: Delivery? = nil) {
        queue.async { [self] in
            var queued = false
            defer {
                if let accepted { Task { @MainActor [queued] in accepted(queued) } }
            }
            guard attached, !detaching, !ended, !bytes.isEmpty else { return }
            for offset in stride(from: 0, to: bytes.count, by: ErhuFrame.maxPayload) {
                let end = min(offset + ErhuFrame.maxPayload, bytes.count)
                guard send(ErhuFrame(kind: .input, payload: bytes.subdata(in: offset..<end))) else { return }
            }
            queued = true
        }
    }

    func sendTaskInput(_ input: TaskInput, to target: VoiceTarget, reply: @escaping Delivery) {
        queue.async { [self] in
            nextStatusRequestID &+= 1
            let request = nextStatusRequestID
            guard attached, !detaching, !ended, enabledCapabilities.contains(.taskInput),
                  pendingInput == nil, pendingTabRequest == nil, !statusChannelClosed, let statusWriter,
                  let epoch = target.epoch, let tab = target.tab, let snapshot = statusSnapshot,
                  snapshot.version.epoch == epoch, snapshot.activeTabID == tab, snapshot.session == target.session,
                  let frame = input.frame(requestID: request, epoch: epoch, tab: tab),
                  case .enqueued = statusWriter.yield(frame) else {
                Task { @MainActor in reply(false) }
                return
            }
            pendingInput = (request, reply)
            queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, pendingInput?.id == request else { return }
                finishTaskInput(false)
            }
        }
    }

    private func finishTaskInput(_ ok: Bool) {
        guard let pendingInput else { return }
        self.pendingInput = nil
        Task { @MainActor in pendingInput.reply(ok) }
    }

    @available(macOS 26, iOS 26, *)
    func uploadClipboard(_ upload: ClipboardUpload) async throws -> String {
        try await upload.upload(to: profile, token: token)
    }

    func resize(_ grid: TerminalGrid, refresh: Bool = false) {
        queue.async { [self] in
            guard attached, !detaching, !ended, refresh || grid != lastSentGrid else { return }
            lastSentGrid = grid
            send(ErhuFrame(kind: .resize, payload: grid.encoded))
        }
    }

    func setMetricsSubscription(_ id: UInt32) {
        queue.async { [self] in
            guard attached, !detaching, !ended, nativeMetricsEnabled, !statusChannelClosed else { return }
            statusWriter?.yield(.metricsSubscription(id))
        }
    }

    func performSPC(_ path: String, target: NativeSPC) {
        queue.async { [self] in
            guard attached, !detaching, !ended, nativeSPCEnabled, !statusChannelClosed,
                  let statusWriter, statusSnapshot?.spc == target, pendingTabRequest == nil,
                  pendingSPC.count < 8, target.items.contains(where: { $0.id == path }),
                  !target.hasChildren(path) else {
                report(.spcFailed)
                return
            }
            nextStatusRequestID &+= 1
            pendingSPC.insert(nextStatusRequestID)
            statusWriter.yield(.spcAction(requestID: nextStatusRequestID, target: target, path: path))
        }
    }

    func changeTab(_ id: UInt64, epoch: UInt64, action: TerminalTabAction) {
        queue.async { [self] in
            guard attached, !detaching, !ended, enabledCapabilities.contains(.tabActions),
                  !statusChannelClosed, let statusWriter, let statusSnapshot, statusSnapshot.canMoveTab,
                  statusSnapshot.version.epoch == epoch, statusSnapshot.tabs.contains(where: { $0.id == id })
            else { return }
            nextStatusRequestID &+= 1
            let request = nextStatusRequestID
            guard pendingMutation == nil, let frame = action.frame(requestID: request, epoch: epoch, tab: id) else {
                report(.tabSelectionFailed(String(localized: "Couldn’t update this tab.")))
                return
            }
            pendingMutation = request
            statusWriter.yield(frame)
            queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, pendingMutation == request else { return }
                pendingMutation = nil
                report(.tabSelectionFailed(ErhuError.timeout.localizedDescription))
            }
        }
    }

    func selectTab(_ id: UInt64, epoch: UInt64) {
        queue.async { [self] in
            guard attached, !detaching, !ended, nativeStatusEnabled, !statusChannelClosed, pendingTabRequest == nil,
                  let statusWriter, let statusSnapshot, statusSnapshot.version.epoch == epoch,
                  statusSnapshot.hasTabs, statusSnapshot.activeTabID != id,
                  statusSnapshot.tabs.contains(where: { $0.id == id }) else { return }
            nextStatusRequestID &+= 1
            statusWriter.yield(.selectTab(requestID: nextStatusRequestID, epoch: epoch, tabID: id))
            pendingTabRequest = nextStatusRequestID
            report(.selectingTab(id))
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
                self.report(.takeoverFailed(String(localized: "The server didn’t confirm the takeover.")))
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

    private func scheduleTimeout(seconds: Int, error: ErhuError = .timeout) {
        deadline?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.end(.failed(error)) }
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
                    self.send(self.terminalAttach(name: name, grid: grid))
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

    @discardableResult private func send(_ frame: ErhuFrame, finish: Bool = false) -> Bool {
        if let outbound {
            if case .enqueued = outbound.yield(TunnelWrite(frame: frame, finish: finish)) { return true }
            return false
        }
        guard let stream else { return false }
        stream.send(content: frame.encoded, contentContext: finish ? .finalMessage : .defaultMessage,
                    isComplete: true, completion: .contentProcessed { [weak self, weak stream] error in
            if let self, let stream, self.stream === stream, let error { self.legacyStreamFailed(error, from: stream) }
        })
        return true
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
        let attempt = UUID()
        tunnelAttempt = attempt
        let (writes, writer) = AsyncStream<TunnelWrite>.makeStream()
        outbound = writer
        let profile = self.profile
        guard case .terminal(let name, let grid) = request else { return }
        let attach = terminalAttach(name: name, grid: grid)
        let nativeStatus = requestsNativeStatus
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
            let tunnel = profile.makeTunnel(inboundStreams: 8)
            var startedAttach = false
            do {
                try await withThrowingTaskGroup(of: Void.self) { tasks in
                    tasks.addTask { [weak self] in
                        try await tunnel.inboundStreams { [weak self] stream in
                            guard stream.directionality == .bidirectional else { return }
                            let channel = ErhuOperationStream(stream)
                            do {
                                let initial = try await channel.next()
                                switch initial.kind {
                                case .offer:
                                    await RemoteOperation.serve(initial, on: channel, report: onOffer)
                                case .statusSnapshot where nativeStatus:
                                    await self?.serveStatus(initial, on: channel, attempt: attempt)
                                default:
                                    throw ErhuError.unexpectedFrame
                                }
                            } catch {
                                try? await channel.send(.operationError, Data("Invalid stream".utf8), finish: true)
                            }
                        }
                    }
                    let stream = try await tunnel.openStream()
                    tunnel.keepalive = .seconds(10)
                    startedAttach = true
                    try await stream.send(attach.encoded)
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
                        guard let self, self.tunnelAttempt == attempt, !self.ended else { return }
                        if takenOver {
                            self.end(.failed(ErhuError.takenOver))
                        } else if closedBeforeResponse {
                            self.attachmentStreamEnded(error: error is CleanStreamEnd ? ErhuError.disconnected : error)
                        } else {
                            self.end(.failed(error))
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
        // Older servers close the stream on an unknown attach frame, before replying.
        // A resume must never fall back to an unconditional attachment.
        guard resumeID == nil, !attached, !sawAttachResponse, usesCapabilities || negotiatesInputMethod else {
            end(.failed(nativeStatusEnabled && !detaching ? ErhuError.nativeStatusLost : error))
            return
        }
        if usesCapabilities {
            requestsNativeStatus = false
            requestsResume = false
        }
        else { negotiatesInputMethod = false }
        clearStatusChannel()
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

    @available(macOS 26, iOS 26, *)
    private func serveStatus(_ initial: ErhuFrame, on stream: ErhuOperationStream, attempt: UUID) async {
        let (frames, writer) = AsyncStream<ErhuFrame>.makeStream()
        let registered = await withCheckedContinuation { continuation in
            queue.async { [self] in
                let accepted = tunnelAttempt == attempt && !ended && requestsNativeStatus
                    && (!attached || nativeStatusEnabled) && statusWriter == nil && !statusChannelClosed
                if accepted { statusWriter = writer }
                continuation.resume(returning: accepted)
            }
        }
        guard registered else {
            try? await stream.finish()
            return
        }
        defer {
            writer.finish()
            queue.async { [self] in
                guard tunnelAttempt == attempt, !ended, !detaching else { return }
                statusChannelClosed = true
                if nativeStatusEnabled {
                    report(.nativeStatus(nil))
                    report(.selectingTab(nil))
                    // Give the terminal stream time to report a more specific close reason, such as takeover.
                    scheduleTimeout(seconds: 1, error: .nativeStatusLost)
                }
            }
        }
        do {
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                tasks.addTask {
                    for await frame in frames { try await stream.send(frame.kind, frame.payload) }
                }
                tasks.addTask { [self] in
                    var assembler = NativeStatusSnapshot.Assembler()
                    var frame = initial
                    while !Task.isCancelled {
                        switch frame.kind {
                        case .statusSnapshot:
                            if let snapshot = try assembler.append(frame.payload) {
                                queue.async { [self] in
                                    guard tunnelAttempt == attempt, !ended, !detaching else { return }
                                    acceptStatusSnapshot(snapshot)
                                }
                            }
                        case .metricsSample:
                            guard frame.payload.count >= 4 else { throw ErhuError.invalidFrame }
                            let id = frame.payload.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                            let sample = HostMetrics.decode(frame.payload.dropFirst(4))
                            queue.async { [self] in
                                guard tunnelAttempt == attempt, nativeMetricsEnabled, !ended, !detaching else { return }
                                report(.metrics(id, sample))
                            }
                        case .statusResult:
                            let result = try JSONDecoder().decode(NativeStatusResult.self, from: frame.payload)
                            queue.async { [self] in
                                guard tunnelAttempt == attempt, !ended, !detaching else { return }
                                acceptStatusResult(result)
                            }
                        default:
                            throw ErhuError.unexpectedFrame
                        }
                        frame = try await stream.next()
                    }
                }
                defer { tasks.cancelAll() }
                _ = try await tasks.next()
            }
        } catch {
            // Let the server close the associated terminal stream on a broken status channel.
            try? await stream.finish()
        }
    }

    private func acceptStatusSnapshot(_ incoming: NativeStatusSnapshot) {
        var snapshot = incoming
        if attached && !nativeSPCEnabled { snapshot.spc = nil }
        if attached && !nativeStatusEnabled { return }
        if attached && !enabledCapabilities.contains(.tabActions) { snapshot.canMoveTab = false }
        if statusSnapshot?.version.epoch != snapshot.version.epoch { pendingMutation = nil }
        if statusSnapshot?.version.epoch != snapshot.version.epoch, pendingTabRequest != nil {
            pendingTabRequest = nil
            report(.selectingTab(nil))
        }
        statusSnapshot = snapshot
        if nativeStatusEnabled {
            deadline?.cancel()
            report(.nativeStatus(snapshot))
        }
    }

    private func acceptStatusResult(_ result: NativeStatusResult) {
        if pendingInput?.id == result.requestId { finishTaskInput(result.status == .ok); return }
        if pendingSPC.remove(result.requestId) != nil {
            if result.status != .ok { report(.spcFailed) }
            return
        }
        if pendingMutation == result.requestId {
            pendingMutation = nil
            if result.status != .ok { report(.tabSelectionFailed(String(localized: "Couldn’t update this tab."))) }
            return
        }
        guard nativeStatusEnabled, pendingTabRequest == result.requestId else { return }
        pendingTabRequest = nil
        report(.selectingTab(nil))
        switch result.status {
        case .ok, .staleSession: break
        case .tabNotFound: report(.tabSelectionFailed(String(localized: "This tab has closed.")))
        case .failed: report(.tabSelectionFailed(String(localized: "The server couldn’t switch tabs.")))
        }
    }

    private func clearStatusChannel() {
        finishTaskInput(false)
        statusWriter?.finish()
        statusWriter = nil
        statusSnapshot = nil
        pendingMutation = nil
        enabledCapabilities.subtract(.nativeUI)
        pendingSPC.removeAll()
        pendingTabRequest = nil
        statusChannelClosed = false
    }

    private func consumeTunnelFrames(_ frames: [ErhuFrame]) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                consumeFrames(frames[...]) { continuation.resume(with: $0) }
            }
        }
    }

    /// Wait for each bounded output batch before processing later frames or asking QUIC for more bytes.
    /// The serial connection queue stays free to send input while the terminal parses the batch.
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
            let message = String(decoding: frame.payload, as: UTF8.self)
            if !attached, resumeID != nil {
                if message == "session_busy" { throw ErhuError.sessionBusy }
                if message == "resume_expired" { throw ErhuError.resumeExpired }
            }
            throw ErhuError.server(message)
        }
        switch (request, frame.kind) {
        case (.sessions, .sessionList):
            end(.sessions(try JSONDecoder().decode(SessionList.self, from: frame.payload)))
        case (.terminal, .ready) where !attached && !usesCapabilities && resumeID == nil:
            try finishAttach(name: frame.payload)
        case (.terminal, .readyWithCapabilities) where !attached && usesCapabilities:
            let (enabled, returnedID, name) = try frame.readyFields()
            guard resumeID == nil || resumeID == returnedID else { throw ErhuError.resumeExpired }
            negotiatesInputMethod = negotiatesInputMethod && enabled.contains(.inputMethod)
            enabledCapabilities = enabled
            if !nativeSPCEnabled { statusSnapshot?.spc = nil }
            if !enabledCapabilities.contains(.tabActions) { statusSnapshot?.canMoveTab = false }
            if !nativeStatusEnabled { clearStatusChannel() }
            try finishAttach(name: name, resumeID: returnedID)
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

    private func finishAttach(name: Data, resumeID: Data? = nil) throws {
        guard !name.isEmpty else { throw ErhuError.invalidFrame }
        deadline?.cancel()
        if nativeStatusEnabled && statusChannelClosed { throw ErhuError.nativeStatusLost }
        attached = true
        if case .terminal(_, let grid) = request { lastSentGrid = grid }
        report(.attached(client: String(decoding: name, as: UTF8.self), resumeID: resumeID, capabilities: enabledCapabilities))
        guard nativeStatusEnabled else { return }
        if let statusSnapshot { report(.nativeStatus(statusSnapshot)) }
        else { scheduleTimeout(seconds: 8, error: .nativeStatusLost) }
    }

    private func end(_ event: Event) {
        guard !ended else { return }
        ended = true
        deadline?.cancel()
        pendingTakeover?.timeout.cancel()
        outbound?.finish()
        clearStatusChannel()
        tunnelTask?.cancel()
        stream?.cancel()
        report(event)
    }

    deinit {
        pendingTakeover?.timeout.cancel()
        outbound?.finish()
        statusWriter?.finish()
        tunnelTask?.cancel()
        stream?.cancel()
    }
}
