import Foundation
import Network
import Observation
import SwiftTerm
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// A suspended QUIC connection may report its failure only after the scene
// becomes active again. Allow one server idle timeout plus one heartbeat.
struct TerminalResume {
    // State belongs to a single scene. The access token stays in Keychain.
    struct Window: Codable, Equatable {
        let serverID: UUID
        let session: String
        let tab: UInt64?
        let resumeID: Data?
    }

    private(set) var active = true
    private var deadline: ContinuousClock.Instant?
    private var attempts = 0
    private static let delays = [0, 1, 2, 4, 8]

    mutating func setActive(_ value: Bool, now: ContinuousClock.Instant = .now) {
        guard active != value else { return }
        active = value
        deadline = value ? now.advanced(by: .seconds(40)) : nil
    }

    mutating func reset() {
        attempts = 0
        deadline = nil
    }

    func canRecover(_ error: Error, now: ContinuousClock.Instant = .now) -> Bool {
        guard attempts < Self.delays.count,
              !active || attempts > 0 || deadline.map({ now < $0 }) == true else { return false }
        switch error {
        case ErhuError.timeout, ErhuError.nativeStatusLost, ErhuError.disconnected: return true
        case NWError.tls: return false
        case is NWError: return true
        default: return false
        }
    }

    var nextDelay: Int? {
        guard active, attempts < Self.delays.count else { return nil }
        return Self.delays[attempts]
    }

    mutating func startedAttempt() { attempts += 1 }
}

@MainActor
@Observable
final class TerminalSession: Identifiable, TerminalViewDelegate {
    enum State: Equatable {
        case idle, connecting, attached, disconnecting, failed(String)

        var canConnect: Bool {
            switch self {
            case .idle, .failed: true
            default: false
            }
        }

        var label: String {
            switch self {
            case .idle: String(localized: "Not Connected")
            case .connecting: String(localized: "Connecting")
            case .attached: String(localized: "Connected")
            case .disconnecting: String(localized: "Detaching")
            case .failed: String(localized: "Connection Lost")
            }
        }
    }

    let id = UUID()
    let name: String
    let terminal: MetalTerminalView
    struct PendingLink: Identifiable, Equatable {
        let id = UUID()
        let target: TerminalLinkTarget
    }

    var followUps = FollowUpQueue()
    @ObservationIgnored private var checkpointing: UUID?
    @ObservationIgnored private var pendingInput = Data()
    @ObservationIgnored private var pendingDraft: ErhuConnection.Delivery?
    private(set) var checkpointNote: String?
    static let autoCheckpoint = "erhu.skipPromptCheckpoints"
    let tabStyles: TerminalTabStyles
    var state = State.idle
    var pendingLink: PendingLink?
    var reviewRemote: ReviewRemote? {
        connection?.reviewRemote(directory: nativeStatus?.activeDirectory ?? "", client: clientName)
    }
    var renderer = ""
    private(set) var takingOver = false
    var takeoverError: String?
    private(set) var takeoverNotice: String?
    private var takeoverNoticeTask: Task<Void, Never>?
    private(set) var operations: [RemoteOperation] = []
    private(set) var clientName = ""
    private(set) var profile: ServerProfile?
    private(set) var nativeStatus: NativeStatusSnapshot?
    private(set) var usesExternalStatus = false
    private(set) var supportsMonitor = false
    private(set) var monitor: HostMonitor?
    private var monitorID: UInt32 = 0
    private(set) var spcMenu: NativeSPC.Menu?
    var spcFailed = false
    private(set) var selectingTabID: UInt64?
    var tabSelectionError: String?
    private let outputQueue = DispatchQueue(label: "dev.erhux.terminal-output", qos: .userInitiated)
    @ObservationIgnored var terminalShortcutsPaused = false
    @ObservationIgnored private var connection: ErhuConnection?
    @ObservationIgnored private var pendingPathCopy: CodexPathCopy?
    private(set) var connectionID = UUID()

    var voiceTarget: VoiceTarget? {
        guard state == .attached, !closing, selectingTabID == nil else { return nil }
        return VoiceTarget(connection: connectionID, session: nativeStatus?.session ?? name,
                           epoch: nativeStatus?.version.epoch, tab: nativeStatus?.activeTabID)
    }

    private var grid = TerminalGrid(columns: 80, rows: 24)
    private var closing = false
    private var detachLifetime: TerminalSession?
    var attachmentPasteError: String?
    private var attachmentPasteTask: Task<Void, Never>?
    private var failedUploads: [ClipboardUpload] = []

    var statusLabel: String {
        #if os(iOS)
        if recovering { return String(localized: "Reconnecting") }
        #endif
        return takeoverNotice ?? state.label
    }
    var isUploadingAttachment: Bool { attachmentPasteTask != nil }
    var canRetryPaste: Bool { !failedUploads.isEmpty }

    #if os(iOS)
    @ObservationIgnored private var resume = TerminalResume()
    @ObservationIgnored private var retry: Task<Void, Never>?
    private(set) var recovering = false
    // Stable across transport reconnects for this window, separate from
    // the per-connection name used by file operations.
    private var resumeID: Data?
    private var lastSession: String?
    private var lastTab: UInt64?
    private var restoreTab = false

    deinit {
        retry?.cancel()
        connection?.disconnect()
    }

    func windowState(serverID: UUID?) -> TerminalResume.Window? {
        guard let serverID, profile != nil else { return nil }
        return .init(serverID: serverID, session: lastSession ?? name, tab: lastTab, resumeID: resumeID)
    }

    func restoreWindow(_ window: TerminalResume.Window, profile: ServerProfile) {
        tabStyles.use(endpoint: profile.endpoint)
        self.profile = profile
        lastSession = window.session
        lastTab = window.tab
        guard let id = window.resumeID, id.count == 16 else {
            state = .failed(String(localized: "Reconnect to this session manually."))
            return
        }
        resumeID = id
        recovering = true
        state = .connecting
        scheduleRecovery()
    }

    func sceneActive(_ active: Bool) {
        guard !closing, resume.active != active else { return }
        resume.setActive(active)
        if !active {
            retry?.cancel()
            retry = nil
        } else if state == .attached {
            endSelection()
            // Refresh the existing transport without sending keystrokes.
            connection?.resize(grid, refresh: true)
            terminal.requestRedraw()
        } else if recovering && connection == nil {
            scheduleRecovery()
        }
    }

    private func cancelRecovery() {
        retry?.cancel()
        retry = nil
        recovering = false
        resumeID = nil
        restoreTab = false
        resume.reset()
    }

    private func scheduleRecovery() {
        guard retry == nil, let delay = resume.nextDelay, let profile, let resumeID else { return }
        let id = connectionID
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, self.connectionID == id, self.recovering,
                  self.resume.active, !self.closing else { return }
            self.retry = nil
            self.resume.startedAttempt()
            do {
                guard let token = try profile.token() else { throw ErhuError.invalidToken }
                self.attach(profile: profile, token: token, sessionName: self.lastSession ?? self.name,
                            resumeID: resumeID)
            } catch {
                self.cancelRecovery()
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    private(set) var selectingText = false

    private func beginSelection() {
        guard !selectingText else { return }
        selectingText = true
        terminal.allowMouseReporting = false
    }

    // SwiftTerm can start a selection from a double tap or the system menu
    // without going through the keyboard toolbar.
    func selectionFinished(source: TerminalView) {
        beginSelection()
    }

    func copyOrSelect() {
        if selectingText || terminal.selectionActive {
            terminal.copy(nil)
        } else {
            beginSelection()
        }
    }

    func endSelection() {
        guard selectingText || terminal.selectionActive else { return }
        terminal.selectNone()
        terminal.allowMouseReporting = true
        selectingText = false
    }
    #endif

    init(name: String, tabStyles: TerminalTabStyles? = nil) {
        self.name = name
        self.tabStyles = tabStyles ?? TerminalTabStyles()
        terminal = MetalTerminalView(frame: .init(x: 0, y: 0, width: 720, height: 440), font: nil)
        WorkspaceTheme.configure(terminal)
        terminal.terminalDelegate = self
        terminal.onSPCKey = { [weak self] key in self?.handleSPCKey(key) ?? false }
        terminal.watchLinks { [weak self] target in self?.handleTerminalLink(target) }
        #if os(macOS)
        terminal.onPasteAttachment = { [weak self] pasteboard in self?.pasteAttachments(from: pasteboard) ?? false }
        terminal.onTabShortcut = { [weak self] in self?.selectTab(using: $0) ?? false }
        #else
        terminal.onPasteImage = { [weak self] image in
            self?.pasteAttachments { [try await ClipboardUpload.image(image)] }
        }
        terminal.onEndSelection = { [weak self] in self?.endSelection() }
        #endif
        terminal.onRenderer = { [weak self] name in
            DispatchQueue.main.async { self?.renderer = name }
        }
    }

    func connect(profile: ServerProfile, token: Data) {
        var sessionName = name
        #if os(iOS)
        // Manual confirmation joins the same session, even after a switch
        // inside Zellij. It does not take over or detach other clients.
        if case .failed = state, self.profile == profile, let lastSession {
            sessionName = lastSession
        }
        cancelRecovery()
        lastSession = sessionName
        lastTab = nil
        #endif
        attach(profile: profile, token: token, sessionName: sessionName)
    }

    private func attach(profile: ServerProfile, token: Data, sessionName: String, resumeID: Data? = nil) {
        cancelAttachmentPaste()
        #if os(macOS)
        terminal.resetSPCInputSource()
        let inputMethod = profile.usesSPCInputMethod
        #else
        let inputMethod = false
        #endif
        connection?.disconnect()
        connectionID = UUID()
        let currentID = connectionID
        if resumeID == nil { resetParser() }
        self.profile = profile
        state = .connecting
        resetNativeStatus()
        let screen = terminal.terminalDimensions
        grid = TerminalGrid(columns: screen.cols, rows: screen.rows)
        let connection = ErhuConnection(profile: profile, token: token,
                                        request: .terminal(name: sessionName == "main" ? "" : sessionName, grid: grid),
                                        inputMethod: inputMethod, resumeID: resumeID) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.connectionID == currentID else {
                    if case .output(_, let consumed) = event { consumed() }
                    return
                }
                self.handle(event)
            }
        }
        self.connection = connection
        connection.start()
    }

    private func resetParser() {
        let feedSender = terminal.feedSender
        outputQueue.sync { feedSender.feed(text: "\u{1b}c") }
    }

    func changeTab(_ id: UInt64, epoch: UInt64, action: TerminalTabAction) {
        guard let snapshot = keyboardTabStatus, snapshot.version.epoch == epoch, snapshot.canMoveTab else { return }
        if case .move(let anchor, _) = action, !snapshot.tabs.contains(where: { $0.id == anchor }) { return }
        connection?.changeTab(id, epoch: epoch, action: action)
    }

    @ObservationIgnored weak var splitPartner: TerminalSession?

    // User selection keeps two different tabs visible. Explicit restore and
    // drag operations manage both targets themselves and use selectTab directly.
    func chooseTab(_ tabID: UInt64, epoch: UInt64) {
        guard let state = keyboardTabStatus, state.version.epoch == epoch,
              state.tabs.contains(where: { $0.id == tabID }) else { return }
        if let partner = splitPartner, let other = partner.keyboardTabStatus,
           other.session == state.session, other.activeTabID == tabID,
           let previous = state.activeTabID, previous != tabID,
           other.tabs.contains(where: { $0.id == previous }) {
            guard selectingTabID == nil, partner.selectingTabID == nil else { return }
            partner.selectTab(previous, epoch: other.version.epoch)
        }
        selectTab(tabID, epoch: epoch)
    }

    func selectTab(_ tabID: UInt64, epoch: UInt64) {
        closeSPC()
        guard state == .attached, !closing else { return }
        // Release selection and restore scrolling even between session snapshots.
        if nativeStatus?.activeTabID != tabID { cancelAttachmentPaste(); followUps.pause() }
        guard nativeStatus?.version.epoch == epoch else { return }
        #if os(macOS)
        terminal.window?.makeFirstResponder(terminal)
        #endif
        connection?.selectTab(tabID, epoch: epoch)
    }

    var keyboardTabStatus: NativeStatusSnapshot? {
        guard state == .attached, !closing, nativeStatus?.hasTabs == true else { return nil }
        return nativeStatus.map(tabStyles.ordered)
    }

    @discardableResult
    func selectTab(using shortcut: TerminalTabShortcut) -> Bool {
        guard !terminalShortcutsPaused, let snapshot = keyboardTabStatus, let id = shortcut.tabID(in: snapshot) else { return false }
        if selectingTabID == nil, id != snapshot.activeTabID {
            chooseTab(id, epoch: snapshot.version.epoch)
        }
        return true
    }

    func disconnect() {
        discardPendingInput()
        followUps.pause()
        closeMonitor()
        closeSPC()
        cancelAttachmentPaste()
        #if os(iOS)
        cancelRecovery()
        if connection == nil { state = .idle; return }
        #endif
        #if os(macOS)
        terminal.resetSPCInputSource()
        #endif
        guard let connection else { return }
        state = .disconnecting
        connection.disconnect()
    }

    func close() {
        #if os(iOS)
        cancelRecovery()
        #endif
        guard connection != nil else { return }
        closing = true
        detachLifetime = self
        disconnect()
    }

    private func handle(_ event: ErhuConnection.Event) {
        switch event {
        case .metrics(let id, let sample):
            monitor?.receive(sample, subscription: id)
        case .attached(let name, let resumeID, let capabilities):
            if state != .disconnecting {
                #if os(iOS)
                // Leave the existing terminal visible until admission succeeds.
                if recovering { resetParser() }
                self.resumeID = resumeID
                restoreTab = recovering
                recovering = false
                resume.reset()
                #endif
                usesExternalStatus = capabilities.usesExternalStatus
                supportsMonitor = usesExternalStatus && capabilities.contains(.nativeMetrics)
                clientName = name
                state = .attached
                // The terminal can complete its first layout during the handshake.
                let dimensions = terminal.terminalDimensions
                grid = TerminalGrid(columns: dimensions.cols, rows: dimensions.rows)
                connection?.resize(grid)
            }
        case .output(let data, let consumed):
            receiveOutput(data, consumed: consumed)
        case .inputMethod(let event):
            #if os(macOS)
            if state == .attached, !closing { terminal.handleSPCInputSource(event) }
            #endif
        case .nativeStatus(let incoming):
            guard state == .attached, !closing else { return }
            let snapshot = incoming?.hasTabs == true ? incoming : nil
            if snapshot?.version.epoch != nativeStatus?.version.epoch ||
                snapshot?.activeTabID != nativeStatus?.activeTabID {
                discardPendingInput()
                cancelAttachmentPaste()
            }
            if snapshot?.spc != spcMenu?.definition { closeSPC() }
            if snapshot == nil { closeMonitor() }
            nativeStatus = snapshot
            followUps.changed(in: self)
            #if os(iOS)
            if let snapshot, !snapshot.session.isEmpty {
                if restoreTab, snapshot.session == lastSession, let lastTab,
                   snapshot.activeTabID != lastTab, snapshot.tabs.contains(where: { $0.id == lastTab }) {
                    selectTab(lastTab, epoch: snapshot.version.epoch)
                }
                restoreTab = false
                lastSession = snapshot.session
                lastTab = snapshot.activeTabID
            }
            #endif
        case .spcFailed:
            if state == .attached, !closing { spcFailed = true }
        case .selectingTab(let tabID):
            selectingTabID = tabID
        case .tabSelectionFailed(let message):
            if state == .attached, !closing { tabSelectionError = message }
        case .takeoverCompleted(let detached):
            takingOver = false
            terminal.scroll(toPosition: 1)
            terminal.requestRedraw()
            takeoverNotice = detached == 0 ? String(localized: "Session Taken Over") : String(localized: "Session Taken Over · Clients Detached: \(detached)")
            takeoverNoticeTask?.cancel()
            takeoverNoticeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { self?.takeoverNotice = nil }
            }
        case .takeoverFailed(let message):
            takingOver = false
            takeoverError = message
        case .operation(let operation):
            enqueueOperation(operation)
        case .closed(let code):
            #if os(iOS)
            cancelRecovery()
            #endif
            switch code {
            case 0 where state == .disconnecting:
                state = .idle
            case 0:
                state = .failed(String(localized: "The remote terminal closed the connection."))
            default:
                state = .failed(String(localized: "The remote terminal exited with code \(code)."))
            }
            finish()
        case .failed(let error):
            #if os(iOS)
            if !closing, state != .disconnecting, resumeID != nil, resume.canRecover(error) {
                finish()
                recovering = true
                state = .connecting
                scheduleRecovery()
                return
            }
            cancelRecovery()
            #endif
            state = .failed(error.localizedDescription)
            finish()
        case .sessions:
            break
        }
    }

    private func receiveOutput(_ data: Data, consumed: @escaping @Sendable () -> Void) {
        guard !closing else { consumed(); return }
        let feedSender = terminal.feedSender
        let currentID = connectionID
        outputQueue.async { [weak self] in
            feedSender.feed(byteArray: Array(data)[...])
            DispatchQueue.main.async { [weak self] in
                if let self, self.connectionID == currentID, !self.closing {
                    #if os(macOS)
                    self.terminal.refreshPreeditPosition()
                    #endif
                    if let copy = self.pendingPathCopy { self.finishPathCopy(copy) }
                }
                consumed()
            }
        }
    }

    func enqueueOperation(_ operation: RemoteOperation) {
        if state == .attached, !closing { operations.append(operation) }
        else { operation.reject() }
    }

    func dequeueOperation() -> RemoteOperation? {
        operations.isEmpty ? nil : operations.removeFirst()
    }

    private func finish() {
        cancelAttachmentPaste()
        #if os(macOS)
        terminal.resetSPCInputSource()
        #endif
        takingOver = false
        takeoverNoticeTask?.cancel()
        takeoverNotice = nil
        clientName = ""
        resetNativeStatus()
        operations.forEach { $0.reject() }
        operations.removeAll()
        connection = nil
        detachLifetime = nil
    }

    private func resetNativeStatus() {
        closeMonitor()
        usesExternalStatus = false
        supportsMonitor = false
        closeSPC()
        spcFailed = false
        discardPendingInput()
        nativeStatus = nil
        followUps.pause()
        selectingTabID = nil
        tabSelectionError = nil
    }

    func cancelAttachmentPaste() {
        pendingPathCopy = nil
        #if os(iOS)
        endSelection()
        #endif
        failedUploads.removeAll()
        attachmentPasteTask?.cancel()
        attachmentPasteTask = nil
        attachmentPasteError = nil
    }

    #if os(macOS)
    private func pasteAttachments(from pasteboard: NSPasteboard) -> Bool {
        let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL] ?? []
        let imageType = pasteboard.availableType(from: [.string, .png, .tiff])
        let hasImage = imageType == .png || imageType == .tiff
        guard !fileURLs.isEmpty || hasImage else { return false }

        let uploads: [ClipboardUpload]
        if !fileURLs.isEmpty {
            uploads = fileURLs.map { .file($0) }
        } else {
            let png = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
                .flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
            guard let png else {
                attachmentPasteError = String(localized: "Couldn’t read the clipboard image.")
                return true
            }
            uploads = [.screenshot(png)]
        }

        pasteAttachments { uploads }
        return true
    }
    #endif

    func feedbackImage(_ data: Data, to target: VoiceTarget) async throws -> String {
        guard #available(macOS 26, iOS 26, *), let connection, voiceTarget == target else { throw ErhuError.disconnected }
        let path = try await connection.uploadClipboard(.screenshot(data))
        guard voiceTarget == target else { throw ErhuError.disconnected }
        return path
    }

    func retryPaste() {
        let uploads = failedUploads
        guard !uploads.isEmpty else { return }
        pasteAttachments { uploads }
    }

    func pasteAttachments(_ load: @escaping @MainActor () async throws -> [ClipboardUpload]) {
        guard let connection, state == .attached, !closing else {
            attachmentPasteError = String(localized: "Connect to an Erhu session first.")
            return
        }
        guard selectingTabID == nil, attachmentPasteTask == nil else {
            #if os(macOS)
            NSSound.beep()
            #endif
            return
        }
        failedUploads.removeAll()
        guard #available(macOS 26, iOS 26, *) else {
            attachmentPasteError = String(localized: "Pasting attachments requires macOS 26 or iOS 26 or later.")
            return
        }
        attachmentPasteTask = Task { [weak self] in
            var uploads: [ClipboardUpload] = []
            do {
                uploads = try await load()
                var pastes: [String] = []
                for upload in uploads {
                    try Task.checkCancellation()
                    let path = try await connection.uploadClipboard(upload)
                    try Task.checkCancellation()
                    // Codex parses a shell-quoted image path and leaves other files as text.
                    let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
                    pastes.append("'\(escaped)' ")
                }
                guard let self, !Task.isCancelled else { return }
                self.attachmentPasteTask = nil
                for text in pastes { self.terminal.pasteText(text) }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.attachmentPasteTask = nil
                self.failedUploads = uploads
                self.attachmentPasteError = error.localizedDescription
            }
        }
    }

    func takeOverDisplay() {
        guard state == .attached, !takingOver else { return }
        takingOver = true
        takeoverNotice = nil
        takeoverNoticeTask?.cancel()
        let dimensions = terminal.terminalDimensions
        grid = TerminalGrid(columns: dimensions.cols, rows: dimensions.rows)
        terminal.scroll(toPosition: 1)
        terminal.requestRedraw()
        #if os(macOS)
        terminal.window?.makeFirstResponder(terminal)
        #endif
        connection?.takeOver(grid)
    }

    func toggleMonitor() {
        if monitor != nil { closeMonitor(); return }
        guard supportsMonitor, state == .attached, !closing, let connection, nativeStatus != nil else { return }
        closeSPC()
        monitorID = monitorID == .max ? 1 : monitorID + 1
        monitor = HostMonitor(subscription: monitorID)
        connection.setMetricsSubscription(monitorID)
    }

    func closeMonitor() {
        guard monitor != nil else { return }
        monitor = nil
        connection?.setMetricsSubscription(0)
    }

    @discardableResult
    func openSPC() -> Bool {
        guard state == .attached, !closing, connection != nil else { return false }
        #if os(macOS)
        terminal.window?.makeFirstResponder(terminal)
        #endif
        if monitor?.pinned == false { closeMonitor() }
        if spcMenu != nil {
            closeSPC()
        } else if let definition = nativeStatus?.spc {
            guard selectingTabID == nil else { return true }
            spcMenu = NativeSPC.Menu(definition: definition)
            #if os(macOS)
            if profile?.usesSPCInputMethod == true {
                terminal.handleSPCInputSource(InputMethodEvent(localScope: UUID()))
            }
            #endif
        } else {
            connection?.sendInput(Data([4]))
        }
        return true
    }

    func closeSPC() {
        guard spcMenu != nil else { return }
        spcMenu = nil
        #if os(macOS)
        terminal.resetSPCInputSource()
        #endif
    }

    func highlightSPC(_ path: String) {
        spcMenu?.highlight(path)
    }

    @discardableResult
    func handleSPCKey(_ input: String) -> Bool {
        if input == "\u{04}" { return openSPC() }
        if spcMenu == nil, let monitor, !monitor.pinned {
            switch input {
            case "\u{1b}", "q": closeMonitor()
            case "j", "\u{1b}[B", "\u{1b}OB": monitor.scrollSteps += 1
            case "k", "\u{1b}[A", "\u{1b}OA": monitor.scrollSteps -= 1
            case "\r", "\n": monitor.showCores.toggle()
            default: break
            }
            return true
        }
        guard var menu = spcMenu else { return false }
        switch menu.handle(input) {
        case .stay: spcMenu = menu
        case .close: closeSPC()
        case .run(let path):
            closeSPC()
            guard menu.definition == nativeStatus?.spc, state == .attached, !closing else { return true }
            if path == "m", supportsMonitor { toggleMonitor() }
            else { connection?.performSPC(path, target: menu.definition) }
        }
        return true
    }

    func sendKey(_ bytes: [UInt8]) {
        followUps.pause()
        submitInput(Data(bytes))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        #if os(macOS)
        terminal.refreshPreeditPosition()
        #endif
        guard newCols > 0, newRows > 0 else { return }
        let size = TerminalGrid(columns: newCols, rows: newRows)
        guard grid != size else { return }
        grid = size
        connection?.resize(grid)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard state == .attached, !closing else { return }
        #if os(macOS)
        guard !terminal.suppressUncommittedInput else { return }
        #endif
        if data.count == 1, data.first == UInt8(ascii: "c"), isCodexTab {
            pendingPathCopy = CodexPathCopy(terminal: terminal, changeCount: Self.clipboardChangeCount)
        }
        followUps.pause()
        submitInput(Data(data))
    }

    func sendTaskInput(_ input: TaskInput, to target: VoiceTarget, reply: @escaping ErhuConnection.Delivery) {
        guard let connection, target == voiceTarget, checkpointing == nil else { reply(false); return }
        connection.sendTaskInput(input, to: target, reply: reply)
    }

    func sendDraft(_ bytes: [UInt8], to target: VoiceTarget, reply: @escaping ErhuConnection.Delivery) {
        guard target == voiceTarget, checkpointing == nil else { reply(false); return }
        submitInput(Data(bytes), draft: reply)
    }

    private func discardPendingInput() {
        checkpointing = nil
        pendingInput.removeAll()
        let cancelled = pendingDraft
        pendingDraft = nil
        cancelled?(false)
    }

    // Delay Return itself, preserving the order of bytes typed while Git is
    // taking the snapshot. A late result must never type into another tab.
    private func submitInput(_ data: Data, draft: ErhuConnection.Delivery? = nil) {
        guard state == .attached, !closing, let transport = connection else { draft?(false); return }
        if checkpointing != nil {
            if data == Data([3]) {
                discardPendingInput()
                connection?.sendInput(data)
                return
            }
            pendingInput.append(data)
            return
        }
        guard data.last == 13, !UserDefaults.standard.bool(forKey: Self.autoCheckpoint),
              let target = voiceTarget, let tab = nativeStatus?.tabs.first(where: { $0.id == target.tab }),
              let agent = tab.processName, FollowUpQueue.agent(agent), tab.activity?.state != .blocked,
              let remote = reviewRemote, !remote.root.isEmpty else {
            transport.sendInput(data, accepted: draft)
            return
        }
        let key = UUID()
        checkpointing = key
        pendingInput = data
        pendingDraft = draft
        Task {
            let issue: String?
            do {
                _ = try await remote.record(agent: agent, target: target)
                issue = nil
            } catch { issue = error.localizedDescription }
            guard checkpointing == key else { return }
            defer { discardPendingInput() }
            guard target == voiceTarget, let live = nativeStatus?.tabs.first(where: { $0.id == target.tab }),
                  live.cwd == tab.cwd, live.processName == agent, live.activity?.state != .blocked else {
                tabSelectionError = String(localized: "Target changed during checkpoint. Input was not sent.")
                return
            }
            checkpointNote = issue
            guard transport === connection else { return }
            let accepted = pendingDraft
            pendingDraft = nil
            transport.sendInput(pendingInput, accepted: accepted)
        }
    }

    private var isCodexTab: Bool {
        guard let status = keyboardTabStatus, selectingTabID == nil,
              let tab = status.tabs.first(where: { $0.id == status.activeTabID }) else { return false }
        return tab.processName == "codex" || tab.processName == "codex-code-mode"
    }

    private static var clipboardChangeCount: Int {
        #if os(macOS)
        NSPasteboard.general.changeCount
        #else
        UIPasteboard.general.changeCount
        #endif
    }

    private func finishPathCopy(_ copy: CodexPathCopy) {
        guard ContinuousClock.now < copy.deadline, isCodexTab, terminal.window?.isKeyWindow == true else {
            pendingPathCopy = nil
            return
        }
        guard copy.confirmed(in: terminal) else { return }
        pendingPathCopy = nil
        guard Self.clipboardChangeCount == copy.changeCount else { return }
        Self.copyText(copy.path)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        #if os(macOS)
        terminal.refreshPreeditPosition()
        #endif
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        if let target = TerminalLinkResolver.parseLink(request.link) {
            handleTerminalLink(target)
        }
    }

    private func handleTerminalLink(_ target: TerminalLinkTarget) {
        pendingLink = PendingLink(target: target)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard state == .attached, !closing, let text = String(data: content, encoding: .utf8) else { return }
        pendingPathCopy = nil
        Self.copyText(text)
    }

    static func copyText(_ text: String) {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
}
