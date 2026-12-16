import AVFoundation

@MainActor
final class VoiceMicrophone {
    private let engine = AVAudioEngine()
    private var tap: VoiceConverter?
    private var notifications: [NSObjectProtocol] = []

    func start() throws -> VoiceAudio {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        #endif
        let (stream, continuation) = VoiceAudio.makeStream(bufferingPolicy: .bufferingOldest(80))
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = VoiceConverter(input: format, sink: continuation) else {
            stop()
            throw VoiceError.microphone
        }
        converter.install(on: input)
        tap = converter
        do { try engine.start() } catch {
            stop()
            throw VoiceError.microphone
        }
        observe(.AVAudioEngineConfigurationChange, object: engine, sink: continuation)
        #if os(iOS)
        observe(AVAudioSession.interruptionNotification, object: session, sink: continuation)
        #endif
        return stream
    }

    private func observe(_ name: Notification.Name, object: AnyObject, sink: VoiceAudio.Continuation) {
        notifications.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
            sink.finish(throwing: VoiceError.interrupted)
        })
    }

    func stop() {
        for token in notifications { NotificationCenter.default.removeObserver(token) }
        notifications.removeAll()
        if let tap {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            tap.finish()
            self.tap = nil
        }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

// Serialize the last audio callback with the end-of-stream flush after removing the tap.
final class VoiceConverter {
    private let converter: AVAudioConverter
    private let sink: VoiceAudio.Continuation
    private let lock = NSLock()
    private var finished = false

    init?(input: AVAudioFormat, sink: VoiceAudio.Continuation) {
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.converter = converter
        self.sink = sink
    }

    func install(on input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 2048, format: converter.inputFormat) { [self] buffer, _ in
            convert(buffer)
        }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        // The sample-rate converter retains the end of the last syllable until EOF.
        while emit(nil, capacity: 1024) {}
        sink.finish()
    }

    func convert(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        let frames = ceil(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate)
        _ = emit(buffer, capacity: AVAudioFrameCount(frames) + 32)
    }

    private func emit(_ buffer: AVAudioPCMBuffer?, capacity: AVAudioFrameCount) -> Bool {
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            sink.finish(throwing: VoiceError.microphone)
            return false
        }
        var consumed = false
        let status = converter.convert(to: output, error: nil) { _, state in
            guard let buffer else { state.pointee = .endOfStream; return nil }
            if consumed { state.pointee = .noDataNow; return nil }
            consumed = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, let samples = output.int16ChannelData else {
            sink.finish(throwing: VoiceError.microphone)
            return false
        }
        if output.frameLength > 0,
           case .dropped = sink.yield(Data(bytes: samples[0], count: Int(output.frameLength) * 2)) {
            sink.finish(throwing: VoiceError.backlog)
            return false
        }
        return status == .haveData && output.frameLength > 0
    }
}
