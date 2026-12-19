import AVFoundation
import Speech

struct AppleASR: SpeechRecognitionProvider {
    let locale: Locale
    var hotwords: [String] = []

    enum Failure: LocalizedError {
        case unavailable, download, permission, failed

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "On-device recognition is unavailable for this language. Choose another language or check Dictation settings.")
            case .download: String(localized: "Download the Apple language pack in Voice Input Settings first.")
            case .permission: String(localized: "Allow ErhuX to use speech recognition in Privacy & Security settings.")
            case .failed: String(localized: "Apple on-device recognition stopped. Check the language pack and Dictation settings.")
            }
        }
    }

    static var modern: Bool {
        if #available(macOS 26, iOS 26, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    static var language: String { UserDefaults.standard.string(forKey: "voice.apple.language") ?? "" }

    init(language: String) {
        locale = language.isEmpty ? .current : Locale(identifier: language)
    }

    @available(macOS 26, iOS 26, *)
    func module() async throws -> SpeechTranscriber {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw Failure.unavailable
        }
        return SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
    }

    // A language installed by the system may still have inventory status .supported
    // for this app. Check installed locales before offering another download.
    @available(macOS 26, iOS 26, *)
    static func isInstalled(_ module: SpeechTranscriber) async -> Bool {
        let installed = await SpeechTranscriber.installedLocales
        if module.selectedLocales.contains(where: { installed.contains($0) }) { return true }
        return await AssetInventory.status(forModules: [module]) == .installed
    }

    func transcribe(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws {
        do {
            if #available(macOS 26, iOS 26, *), Self.modern {
                let transcriber = try await module()
                guard await Self.isInstalled(transcriber) else {
                    throw Failure.download
                }
                try await analyze(audio, module: transcriber, update: update)
            } else {
                try await dictate(audio, update: update)
            }
        } catch let error as Failure { throw error }
        catch let error as VoiceError { throw error }
        catch { throw Failure.failed }
    }

    @available(macOS 26, iOS 26, *)
    private func analyze(_ audio: VoiceAudio, module: SpeechTranscriber,
                         update: @escaping @Sendable (String) async -> Void) async throws {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              let converter = AVAudioConverter(from: Self.pcm, to: format) else { throw Failure.unavailable }
        let analyzer = SpeechAnalyzer(modules: [module])
        if !hotwords.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hotwords
            try? await analyzer.setContext(context)
        }
        let results = Task {
            var confirmed = ""
            for try await result in module.results {
                let draft = confirmed + String(result.text.characters)
                if result.isFinal { confirmed = draft }
                await update(draft)
            }
        }
        do {
            let input = audio.map { data in
                let source = try Self.buffer(data)
                if format == source.format { return AnalyzerInput(buffer: source) }
                let count = ceil(Double(source.frameLength) * format.sampleRate / Self.pcm.sampleRate)
                guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count) + 32)
                else { throw Failure.failed }
                var used = false
                let status = converter.convert(to: output, error: nil) { _, state in
                    if used { state.pointee = .noDataNow; return nil }
                    used = true
                    state.pointee = .haveData
                    return source
                }
                guard status != .error else { throw Failure.failed }
                return AnalyzerInput(buffer: output)
            }
            _ = try await analyzer.analyzeSequence(input)
            try Task.checkCancellation()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await results.value
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                           channels: 1, interleaved: false)!

    private static func buffer(_ data: Data) throws -> AVAudioPCMBuffer {
        let count = AVAudioFrameCount(data.count / 2)
        guard count > 0, data.count.isMultiple(of: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: count),
              let samples = buffer.int16ChannelData else { throw Failure.failed }
        buffer.frameLength = count
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples[0], count: data.count))
        return buffer
    }

    // Older systems have a per-request duration limit. Keep capturing into the bounded
    // audio stream while each segment finishes, without treating silence as a release.
    private func dictate(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw Failure.permission }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition,
              recognizer.isAvailable else { throw Failure.unavailable }
        var iterator = audio.makeAsyncIterator()
        var confirmed = ""
        while let first = try await iterator.next() {
            try Task.checkCancellation()
            guard recognizer.supportsOnDeviceRecognition else { throw Failure.unavailable }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            request.contextualStrings = hotwords
            let (results, sink) = AsyncThrowingStream<String, Error>.makeStream()
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    sink.yield(result.bestTranscription.formattedString)
                    if result.isFinal { sink.finish() }
                } else if let error {
                    if (error as NSError).code == 1110 { sink.finish() }
                    else { sink.finish(throwing: Failure.failed) }
                }
            }
            let prefix = confirmed
            let listener = Task {
                var current = prefix
                for try await result in results {
                    current = prefix + result
                    await update(current)
                }
                return current
            }
            defer { task.cancel(); listener.cancel() }
            request.append(try Self.buffer(first))
            var size = first.count
            while size < 45 * 32000, task.state != .completed, let data = try await iterator.next() {
                request.append(try Self.buffer(data))
                size += data.count
            }
            request.endAudio()
            confirmed = try await withTaskCancellationHandler {
                try await listener.value
            } onCancel: {
                listener.cancel()
            }
        }
    }
}
