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
    enum Phase { case idle, recording, finishing, editing, minimized }

    private(set) var phase = Phase.idle
    private(set) var target: VoiceTarget?
    private(set) var started = Date()
    var text = ""
    var message: String?
    var showSettings = false
    var alert: String?
    // The native text views use UTF-16 selections. Do not count Swift Characters here.
    @ObservationIgnored var selection = NSRange(location: 0, length: 0)
    @ObservationIgnored var restoreFocus = false
    @ObservationIgnored private var base = ""
    @ObservationIgnored private var previous: Phase = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var microphone: VoiceMicrophone?
    @ObservationIgnored private var holdID: UUID?
    #if os(macOS)
    @ObservationIgnored var heldKey: VoiceShortcut?
    #endif

    var busy: Bool { phase == .recording || phase == .finishing }
    var panelVisible: Bool { phase == .editing || (busy && previous == .editing) }
    var insertion: String {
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
        send(bytes[...])
        discard()
    }

    func tryVoice() {
        guard phase == .idle else { return }
        target = nil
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
        case .finishing: break
        }
    }

    func press(target: VoiceTarget?) {
        guard !busy, target != nil || phase != .idle else { return }
        do {
            guard let recognizer = try VoiceProvider.selected.recognizer() else {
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
            let mic = VoiceMicrophone()
            let audio = try mic.start()
            microphone = mic
            start(target: target, provider: recognizer, audio: audio)
        } catch { alert = error.localizedDescription }
    }

    func start(target: VoiceTarget?, provider: any SpeechRecognitionProvider, audio: VoiceAudio) {
        guard !busy else { return }
        let id = UUID()
        holdID = id
        previous = phase
        if phase == .idle { self.target = target }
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
                self.complete(error: self.phase == .recording ? VoiceError.interrupted.localizedDescription : nil)
            } catch {
                guard let self, self.holdID == id else { return }
                let message = (error as? AppleASR.Failure)?.localizedDescription ??
                    (error as? VoiceError)?.localizedDescription ?? String(localized: "Couldn’t connect to the voice service. Check your network, API key, and resource plan.")
                self.complete(error: message)
            }
        }
    }

    private func receive(_ result: String, id: UUID) {
        guard id == holdID, !result.isEmpty else { return }
        text = base + result
    }

    func release() {
        guard phase == .recording else { return }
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
        stop()
        message = error
        if text == base && error == nil {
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
            selection = NSRange(location: text.utf16.count, length: 0)
            restoreFocus = false
            phase = .editing
        }
        base = ""
    }

    private func stop() {
        holdID = nil
        task?.cancel()
        task = nil
        timeout?.cancel()
        timeout = nil
        microphone?.stop()
        microphone = nil
    }

    func cancelHold() {
        guard busy else { return }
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
        text = ""
        base = ""
        message = nil
        selection = NSRange(location: 0, length: 0)
        restoreFocus = false
    }
}
