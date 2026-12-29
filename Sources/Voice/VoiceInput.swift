import AVFoundation
import Observation
import Speech
import SwiftTerm

struct VoiceTarget: Equatable {
    let connection: UUID
    let session: String
    let epoch: UInt64?
    let tab: UInt64?
}

@MainActor
@Observable
final class VoiceInput {
    enum Phase { case idle, recording, finishing, refining, editing, minimized }

    private(set) var phase = Phase.idle
    private(set) var target: VoiceTarget?
    private(set) var started = Date()
    var text = "" {
        didSet { if text != oldValue { original = nil; retryText = nil; refined = false } }
    }
    private(set) var original: String?
    private(set) var editorRevision = 0
    private let loadRefiner: (() throws -> VoiceRefiner?)?
    let library: VoiceLibrary
    private(set) var retryText: String?
    private(set) var editRange: NSRange?
    var editingByVoice: Bool { editRange != nil }
    var canRetry: Bool { hasKey && DictationMode.current(library.defaults) != .raw }
    var canEditByVoice: Bool { !text.isEmpty && canRetry }
    private(set) var hasKey = false
    @ObservationIgnored var projectWords: [String] = []
    @ObservationIgnored private var vocabulary = VoiceVocabulary()
    @ObservationIgnored var context: VoiceContext?
    @ObservationIgnored private var draftContext: VoiceContext?
    @ObservationIgnored private var draftWords = [String]()
    @ObservationIgnored private var learningBase: VoiceSample?
    @ObservationIgnored private var earlierEdits: [(sample: VoiceSample, draft: String)] = []
    @ObservationIgnored private var transform: VoiceTransform?
    @ObservationIgnored private var expandedSnippet = false
    private(set) var refined = false

    // Only independent dictation segments may overlap. Edits depend on the complete draft.
    private struct Segment {
        let raw: String
        let fallback: String
        let result: Task<String, Error>
    }
    @ObservationIgnored private var segments = [Segment]()
    @ObservationIgnored private var batchPrefix = ""

    var canAppend: Bool {
        phase == .refining && !editingByVoice && !retrying && !expandedSnippet && (1..<4).contains(segments.count)
    }
    @ObservationIgnored private var releasedAt: TimeInterval?
    @ObservationIgnored private var startupMS = 0
    @ObservationIgnored private var finalMS = 0
    @ObservationIgnored private var retrying = false
    @ObservationIgnored private var replacementSelection: NSRange?
    @ObservationIgnored private lazy var mic = VoiceMicrophone()

    init(library: VoiceLibrary? = nil, loadRefiner: (() throws -> VoiceRefiner?)? = nil) {
        self.library = library ?? .shared
        self.loadRefiner = loadRefiner
    }

    // Allocate the reusable engine after permission, without opening the input or activating a session.
    func prepareMicrophone() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { _ = mic }
    }

    func refreshKey() {
        hasKey = loadRefiner != nil || (try? VoiceSecret.deepseek.exists()) == true
    }

    func confirmEdits() {
        if let learningBase { library.confirm(learningBase, final: text) }
        for edit in earlierEdits where text.hasPrefix(edit.draft) {
            library.confirm(edit.sample, final: edit.draft)
        }
        earlierEdits.removeAll()
        learningBase = nil
    }

    func copyDraft() {
        confirmEdits()
        TerminalSession.copyText(text)
        message = String(localized: "Copied")
    }

    var message: String?
    var showSettings = false
    var alert: String?
    // The native text views use UTF-16 selections. Do not count Swift Characters here.
    var selection = NSRange(location: 0, length: 0)
    @ObservationIgnored var restoreFocus = false
    @ObservationIgnored private var base = ""
    private var transcript = ""
    @ObservationIgnored private var previous: Phase = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var microphone: VoiceMicrophone?
    @ObservationIgnored private var holdID: UUID?
    #if os(macOS)
    @ObservationIgnored var heldKey: VoiceShortcut?
    #endif

    var busy: Bool { phase == .recording || phase == .finishing || phase == .refining }
    var panelVisible: Bool { phase == .editing || phase == .refining || (busy && previous == .editing) }
    var insertion: String { Self.clean(text) }
    nonisolated static func clean(_ text: String) -> String {
        // The transcript itself must never contain Return, Tab or escape sequences.
        var value = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) || scalar == "\t" { value.append(" ") }
            else if scalar.value >= 32 && !(127...159).contains(scalar.value) { value.unicodeScalars.append(scalar) }
        }
        return value
    }

    func canInsert(into current: VoiceTarget?) -> Bool {
        phase == .editing && target != nil && target == current &&
            !insertion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func insert(into current: VoiceTarget?, bracketed: Bool, submit: Bool,
                send: (ArraySlice<UInt8>) -> Void) {
        guard canInsert(into: current) else { return }
        // SwiftTerm delivers pasteText asynchronously. Keep the paste and the
        // optional Return in a single input batch, with Return outside the paste.
        var bytes = bracketed ? EscapeSequences.bracketedPasteStart : []
        bytes.append(contentsOf: insertion.utf8)
        if bracketed { bytes.append(contentsOf: EscapeSequences.bracketedPasteEnd) }
        if submit { bytes.append(0x0d) }
        confirmEdits()
        send(bytes[...])
        discard()
    }

    func continueDraft(_ draft: String, in current: VoiceTarget) {
        guard phase == .idle, !draft.isEmpty else { return }
        target = current
        text = draft
        selection = NSRange(location: draft.utf16.count, length: 0)
        phase = .minimized
    }

    func tryVoice() {
        guard phase == .idle else { return }
        target = nil
        draftContext = nil
        draftWords = []
        phase = .editing
    }

    private func requestAccess(legacy: Bool) {
        Task {
            if legacy {
                let status = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                }
                guard status == .authorized else { alert = AppleASR.Failure.permission.localizedDescription; return }
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else { alert = VoiceError.microphone.localizedDescription; return }
            #if os(iOS)
            alert = String(localized: "The microphone is ready. Tap it again to start recording.")
            #else
            alert = String(localized: "The microphone is ready. Press and hold again to speak.")
            #endif
        }
    }

    func toggleRecording(target: VoiceTarget?) {
        switch phase {
        case .idle, .editing, .minimized: press(target: target)
        case .recording: release()
        case .refining where canAppend: press(target: target)
        case .finishing, .refining: break
        }
    }

    func toggleVoiceEdit() {
        if phase == .recording, editingByVoice { release(); return }
        guard phase == .editing, canEditByVoice else { return }
        guard selection.length == 0 || Range(selection, in: text) != nil else {
            message = String(localized: "Select the text again to edit it.")
            return
        }
        press(target: target, edit: true)
    }

    func press(target: VoiceTarget?, edit: Bool = false) {
        guard !busy || (canAppend && !edit), target != nil || phase != .idle else { return }
        do {
            let before = ProcessInfo.processInfo.systemUptime
            let mode = DictationMode.current(library.defaults)
            let scope = phase == .idle ? context : draftContext
            let words = phase == .idle ? projectWords : draftWords
            let project = scope?.root.map { ($0 as NSString).lastPathComponent }
            let hints = library.vocabulary(project: edit || target == nil ? [] : [project].compactMap { $0 } + words,
                                            mode: mode, context: target == nil ? nil : scope)
            guard let recognizer = try VoiceProvider.selected.recognizer(hotwords: hints.hotwords) else {
                showSettings = true
                return
            }
            let legacy = recognizer is AppleASR && !AppleASR.modern
            if legacy && SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                requestAccess(legacy: true)
                return
            }
            if legacy && SFSpeechRecognizer.authorizationStatus() != .authorized {
                throw AppleASR.Failure.permission
            }
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined: requestAccess(legacy: false); return
            case .authorized: break
            default: throw VoiceError.microphone
            }
            let audio = try mic.start()
            microphone = mic
            startupMS = Int((ProcessInfo.processInfo.systemUptime - before) * 1000)
            start(target: target, provider: recognizer, audio: audio, edit: edit, hints: hints)
        } catch { alert = error.localizedDescription }
    }

    func start(target: VoiceTarget?, provider: any SpeechRecognitionProvider, audio: VoiceAudio,
               edit: Bool = false, hints: VoiceVocabulary? = nil) {
        guard !busy || (canAppend && !edit) else { return }
        if canAppend {
            // Cancel the waiter, leaving the independent requests running.
            task?.cancel()
            transcript = ""
            releasedAt = nil
        }
        if edit {
            guard phase == .editing, !text.isEmpty else { return }
            guard selection.length == 0 || Range(selection, in: text) != nil else { return }
            editRange = selection.length > 0 ? selection : NSRange(location: 0, length: text.utf16.count)
        }
        let id = UUID()
        holdID = id
        previous = canAppend ? .editing : phase
        refined = false
        if phase == .idle {
            self.target = target
            draftContext = target == nil ? nil : context
            draftWords = target == nil ? [] : projectWords
        }
        vocabulary = hints ?? library.vocabulary(project: draftWords, mode: DictationMode.current(library.defaults),
                                                 context: draftContext)
        base = text
        started = Date()
        message = nil
        phase = .recording
        task = Task { [weak self] in
            do {
                try await provider.transcribe(audio) { [weak self] result in
                    await self?.receive(result, id: id)
                }
                guard let self, self.holdID == id else { return }
                if self.phase == .recording {
                    self.complete(error: VoiceError.interrupted.localizedDescription)
                } else {
                    self.finishTranscript(id: id)
                }
            } catch {
                guard let self, self.holdID == id else { return }
                let message = (error as? AppleASR.Failure)?.localizedDescription ??
                    (error as? VoiceError)?.localizedDescription ?? String(localized: "Couldn’t connect to the voice service. Check your network, API key, and resource plan.")
                self.complete(error: message)
            }
        }
    }

    private func receive(_ result: String, id: UUID) {
        guard id == holdID, phase != .refining, transcript != result,
              !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        transcript = result
        if !editingByVoice { text = base + result }
    }

    var liveText: String { editingByVoice ? transcript : text }

    func apply(_ action: VoiceTransform) {
        guard phase == .editing, canEditByVoice else { return }
        let range = selection.length == 0 ? NSRange(location: 0, length: text.utf16.count) : selection
        guard let selected = Range(range, in: text) else {
            message = String(localized: "Select the text again to edit it.")
            return
        }
        let input = String(text[selected])
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let id = UUID()
        holdID = id
        previous = .editing
        base = text
        transcript = input
        transform = action
        editRange = range
        message = nil
        finishTranscript(id: id)
    }

    func insertSnippet(_ snippet: VoiceSnippet) {
        guard phase == .editing, Range(selection, in: text) != nil else { return }
        let before = text
        text = (before as NSString).replacingCharacters(in: selection, with: snippet.expansion)
        original = before
        selection = NSRange(location: selection.location + snippet.expansion.utf16.count, length: 0)
        learningBase = nil
        editorRevision += 1
    }

    private func processor(_ input: String) throws -> VoiceRefiner? {
        let defaults = library.defaults
        let mode = DictationMode.current(defaults)
        guard mode != .raw else { return nil }
        if let loadRefiner { return try loadRefiner() }
        if !editingByVoice && !retrying && DictationMode.isSimple(input)
            && (mode == .cleanup || defaults.string(forKey: DeepSeekRefinement.promptKey) == nil)
            && vocabulary.hints(for: input).isEmpty { return nil }
        guard let credential = try VoiceSecret.deepseek.read() else { return nil }
        if let transform {
            return try DeepSeekRefinement.configured(data: credential, defaults: defaults, instruction: transform.instruction(in: defaults))
        }
        let source = editRange.map { (base as NSString).substring(with: $0) }
        return try DeepSeekRefinement.configured(data: credential, defaults: defaults,
                                                 hints: vocabulary.hints(for: input), edit: source)
    }

    private func finishTranscript(id: UUID) {
        timeout?.cancel()
        timeout = nil
        if let releasedAt { finalMS = Int((ProcessInfo.processInfo.systemUptime - releasedAt) * 1000) }
        let transcript = self.transcript
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if segments.isEmpty { complete(error: nil) }
            else { awaitSegments(id: id) }
            return
        }
        if !editingByVoice, !retrying, let expansion = VoiceSnippet.expand(transcript, in: library.snippets) {
            expandedSnippet = true
            if segments.isEmpty {
                text = base + expansion
                original = base + transcript
                complete(error: nil)
            } else {
                segments.append(Segment(raw: transcript, fallback: expansion, result: Task { expansion }))
                awaitSegments(id: id)
            }
            return
        }
        if !editingByVoice {
            processDictation(transcript, id: id)
            return
        }
        do {
            let refine = try processor(transcript)
            guard let refine else {
                complete(error: String(localized: "Enable cleanup and save a key first."))
                return
            }
            phase = .refining
            task = Task { [weak self] in
                do {
                    let result = try await refine(transcript)
                    guard let self, self.holdID == id else { return }
                    guard let range = self.editRange else { return }
                    self.text = (self.base as NSString).replacingCharacters(in: range, with: result)
                    self.replacementSelection = NSRange(location: range.location, length: result.utf16.count)
                    if self.text != self.base { self.original = self.base }
                    self.refined = true
                    self.complete(error: nil)
                } catch {
                    guard let self, self.holdID == id else { return }
                    let failure = error as? DeepSeekRefinement.Failure ?? .unavailable
                    self.complete(error: failure.localizedDescription)
                }
            }
        } catch {
            complete(error: DeepSeekRefinement.Failure.unavailable.localizedDescription)
        }
    }

    private func processDictation(_ raw: String, id: UUID) {
        let mode = DictationMode.current(library.defaults)
        let spelling = vocabulary.spelling(for: raw, mode: mode)
        let job: Task<String, Error>
        do {
            let refine = try processor(spelling.text)
            if refine == nil && segments.isEmpty {
                text = base + spelling.text
                if raw != spelling.text { original = base + raw }
                complete(error: retrying ? String(localized: "Enable cleanup and save a key first.") : nil)
                return
            }
            job = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                guard let refine else { return spelling.text }
                let output = try await refine(spelling.text)
                try Task.checkCancellation()
                guard VoiceIntegrity.accepts(output, for: spelling) else {
                    throw DeepSeekRefinement.Failure.changedMeaning
                }
                return output
            }
        } catch {
            job = Task { throw error }
        }
        if segments.isEmpty { batchPrefix = base }
        segments.append(Segment(raw: raw, fallback: spelling.text, result: job))
        awaitSegments(id: id)
    }

    private func awaitSegments(id: UUID) {
        base = batchPrefix
        transcript = segments.map(\.raw).joined()
        text = base + transcript
        phase = .refining
        task = Task { [weak self, segments] in
            var combined = ""
            var failure: DeepSeekRefinement.Failure?
            for segment in segments {
                do { combined += try await segment.result.value }
                catch {
                    combined += segment.fallback
                    failure = error as? DeepSeekRefinement.Failure ?? .unavailable
                }
                guard !Task.isCancelled else { return }
            }
            guard let self, self.holdID == id else { return }
            let raw = self.text
            self.text = self.base + combined
            if raw != self.text { self.original = raw }
            self.refined = failure == nil
            self.complete(error: failure?.localizedDescription)
        }
    }

    func recover(_ value: String, target: VoiceTarget?, retry: Bool = false) {
        guard phase == .idle else { return }
        self.target = target
        draftContext = target == nil ? nil : context
        draftWords = target == nil ? [] : projectWords
        phase = .editing
        text = value
        selection = NSRange(location: text.utf16.count, length: 0)
        refreshKey()
        if retry {
            retryText = value
            retryCleanup()
        }
    }

    func retryCleanup() {
        guard phase == .editing, let raw = retryText, text.hasSuffix(raw) else { return }
        let id = UUID()
        previous = phase
        base = String(decoding: text.utf8.dropLast(raw.utf8.count), as: UTF8.self)
        transcript = raw
        holdID = id
        retrying = true
        vocabulary = library.vocabulary(project: draftWords, mode: DictationMode.current(library.defaults), context: draftContext)
        finishTranscript(id: id)
    }

    func useOriginal() {
        if phase == .refining {
            complete(error: nil)
        } else if phase == .editing, let original {
            text = original
            learningBase = nil
            selection = NSRange(location: text.utf16.count, length: 0)
            editorRevision += 1
            message = nil
        }
    }

    func release() {
        guard phase == .recording else { return }
        releasedAt = ProcessInfo.processInfo.systemUptime
        phase = .finishing
        microphone?.stop()
        microphone = nil
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.complete(error: VoiceError.timeout.localizedDescription)
        }
    }

    func interrupt() {
        #if os(macOS)
        heldKey = nil
        #endif
        if phase == .recording { complete(error: VoiceError.interrupted.localizedDescription) }
    }

    private func complete(error: String?) {
        let wasEditing = editingByVoice
        let empty = transcript.isEmpty
        if let releasedAt, phase != .recording {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - releasedAt) * 1000)
            library.timing = (startupMS, phase == .refining ? finalMS : elapsed,
                              phase == .refining ? max(0, elapsed - finalMS) : 0)
        }
        if !wasEditing && !empty {
            let result = String(decoding: text.utf8.dropFirst(base.utf8.count), as: UTF8.self)
            if !expandedSnippet { library.record(raw: transcript, result: result) }
            retryText = error == nil || expandedSnippet || segments.count > 1 ? nil : result
            // Supplementing speech must not discard a manual correction. Keep a
            // bounded snapshot only until confirmation, while the prefix still matches.
            if !retrying, let prior = learningBase, library.defaults.bool(forKey: VoiceLibrary.learnKey),
               base.utf8.count <= 16384, base.hasPrefix(prior.prefix), base != prior.prefix + prior.cleaned {
                earlierEdits.append((prior, base))
                if earlierEdits.count > 7 { earlierEdits.removeFirst() }
            }
            // An attached tab without a reported directory is not a local tryout.
            // Never turn its project terms into global corrections.
            let scoped = target == nil || draftContext != nil
            learningBase = !expandedSnippet && scoped && library.defaults.bool(forKey: VoiceLibrary.learnKey)
                ? VoiceSample(raw: transcript, cleaned: result, prefix: base, context: draftContext, id: holdID ?? UUID())
                : nil
        } else if wasEditing {
            learningBase = nil
        }
        stop()
        message = error
        if wasEditing && error != nil { message = String(localized: "Voice edit failed. The draft was kept.") }
        if empty && error == nil {
            #if os(iOS)
            message = String(localized: "No speech recognized. Tap the mic to try again.")
            #else
            message = String(localized: "No speech recognized. Press and hold to try again.")
            #endif
        }
        if text.isEmpty {
            phase = previous == .editing ? .editing : .idle
            if phase == .idle { target = nil }
            alert = message
        } else {
            selection = replacementSelection ?? NSRange(location: text.utf16.count, length: 0)
            replacementSelection = nil
            restoreFocus = false
            phase = .editing
        }
        base = ""
    }

    private func stop() {
        holdID = nil
        for segment in segments { segment.result.cancel() }
        segments.removeAll()
        batchPrefix = ""
        editRange = nil
        transform = nil
        expandedSnippet = false
        releasedAt = nil
        retrying = false
        transcript = ""
        task?.cancel()
        task = nil
        timeout?.cancel()
        timeout = nil
        microphone?.stop()
        microphone = nil
    }

    func cancelHold() {
        if phase == .refining { useOriginal(); return }
        guard busy else { return }
        if !segments.isEmpty {
            task?.cancel()
            timeout?.cancel()
            microphone?.stop()
            microphone = nil
            let id = UUID()
            holdID = id
            awaitSegments(id: id)
            return
        }
        stop()
        text = base
        base = ""
        phase = previous
        if phase == .idle { target = nil }
    }

    func minimize() {
        guard phase == .editing else { return }
        phase = .minimized
    }

    func restore() {
        guard phase == .minimized else { return }
        phase = .editing
    }

    func discard() {
        stop()
        phase = .idle
        target = nil
        draftContext = nil
        draftWords = []
        text = ""
        refined = false
        learningBase = nil
        earlierEdits.removeAll()
        base = ""
        message = nil
        selection = NSRange(location: 0, length: 0)
        restoreFocus = false
    }
}
