import Foundation
import Observation
import SwiftTerm
#if os(macOS)
import AppKit
#else
import UIKit
#endif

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
            case .idle: "未连接"
            case .connecting: "正在连接"
            case .attached: "已连接"
            case .disconnecting: "正在分离"
            case .failed: "连接中断"
            }
        }
    }

    let id = UUID()
    let name: String
    let terminal: MetalTerminalView
    var state = State.idle
    var reviewPath: String?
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
    private(set) var selectingTabID: UInt64?
    var tabSelectionError: String?
    private var showingScrollback = false
    private let outputQueue = DispatchQueue(label: "dev.erhux.terminal-output", qos: .userInitiated)
    private var connection: ErhuConnection?
    private var connectionID = UUID()
    private var grid = TerminalGrid(columns: 80, rows: 24)
    private var closing = false
    private var detachLifetime: TerminalSession?
    var attachmentPasteError: String?
    private var attachmentPasteTask: Task<Void, Never>?
    private var failedUploads: [ClipboardUpload] = []

    var statusLabel: String { takeoverNotice ?? state.label }
    var isUploadingAttachment: Bool { attachmentPasteTask != nil }
    var canRetryPaste: Bool { !failedUploads.isEmpty }

    #if os(iOS)
    private(set) var selectingText = false

    func copyOrSelect() {
        if terminal.getSelection()?.isEmpty == false {
            terminal.copy(nil)
        } else {
            selectingText = true
            terminal.allowMouseReporting = false
        }
    }

    func endSelection() {
        guard selectingText else { return }
        terminal.clearSelection()
        terminal.allowMouseReporting = true
        selectingText = false
    }
    #endif

    init(name: String) {
        self.name = name
        terminal = MetalTerminalView(frame: .init(x: 0, y: 0, width: 720, height: 440), font: nil)
        WorkspaceTheme.configure(terminal)
        terminal.terminalDelegate = self
        terminal.watchFilePaths { [weak self] path in self?.reviewPath = path }
        #if os(macOS)
        terminal.onPasteAttachment = { [weak self] pasteboard in self?.pasteAttachments(from: pasteboard) ?? false }
        terminal.onOpenSPC = { [weak self] in self?.openSPC() ?? false }
        terminal.onTabShortcut = { [weak self] in self?.selectTab(using: $0) ?? false }
        #else
        terminal.onPasteImage = { [weak self] image in
            self?.pasteAttachments { [try await ClipboardUpload.image(image)] }
        }
        terminal.onCopy = { [weak self] in self?.endSelection() }
        #endif
        terminal.onRenderer = { [weak self] name in
            DispatchQueue.main.async { self?.renderer = name }
        }
    }

    func connect(profile: ServerProfile, token: Data) {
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
        let feedSender = terminal.feedSender
        // Finish any in-flight output from the old connection before resetting the parser.
        outputQueue.sync { feedSender.feed(text: "\u{1b}c") }
        self.profile = profile
        state = .connecting
        resetNativeStatus()
        showingScrollback = false
        let screen = terminal.terminalDimensions
        grid = TerminalGrid(columns: screen.cols, rows: screen.rows)
        let connection = ErhuConnection(profile: profile, token: token,
                                        request: .terminal(name: name == "main" ? "" : name, grid: grid),
                                        inputMethod: inputMethod) { [weak self] event in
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

    func selectTab(_ tabID: UInt64, epoch: UInt64) {
        guard state == .attached, !closing, !showingScrollback else { return }
        #if os(macOS)
        terminal.window?.makeFirstResponder(terminal)
        #endif
        if nativeStatus?.activeTabID != tabID { cancelAttachmentPaste() }
        connection?.selectTab(tabID, epoch: epoch)
    }

    #if os(macOS)
    var keyboardTabStatus: NativeStatusSnapshot? {
        guard state == .attached, !closing, !showingScrollback,
              let nativeStatus, nativeStatus.barRow != nil else { return nil }
        return nativeStatus
    }

    @discardableResult
    func selectTab(using shortcut: TerminalTabShortcut) -> Bool {
        guard let snapshot = keyboardTabStatus, let id = shortcut.tabID(in: snapshot) else { return false }
        if selectingTabID == nil, id != snapshot.activeTabID {
            selectTab(id, epoch: snapshot.version.epoch)
        }
        return true
    }
    #endif

    func nativeStatusRow(in viewport: CGSize) -> CGRect? {
        guard state == .attached, !showingScrollback, let row = nativeStatus?.barRow,
              row < Int(grid.rows) else { return nil }
        let dimensions = terminal.terminalDimensions
        guard dimensions.rows > row else { return nil }
        let terminalSize = terminal.getOptimalFrameSize().size
        let rowHeight = terminalSize.height / CGFloat(dimensions.rows)
        let bottom = CGFloat(row + 1) * rowHeight
        guard rowHeight > 0, bottom <= viewport.height + 0.5 else { return nil }
        return CGRect(x: 0, y: CGFloat(row) * rowHeight,
                      width: min(viewport.width, terminalSize.width), height: rowHeight)
    }

    func disconnect() {
        cancelAttachmentPaste()
        #if os(macOS)
        terminal.resetSPCInputSource()
        #endif
        guard let connection else { return }
        state = .disconnecting
        connection.disconnect()
    }

    func close() {
        guard connection != nil else { return }
        closing = true
        detachLifetime = self
        disconnect()
    }

    private func handle(_ event: ErhuConnection.Event) {
        switch event {
        case .attached(let name):
            if state != .disconnecting {
                clientName = name
                state = .attached
                connection?.resize(grid)
            }
        case .output(let data, let consumed):
            receiveOutput(data, consumed: consumed)
        case .inputMethod(let event):
            #if os(macOS)
            if state == .attached, !closing { terminal.handleSPCInputSource(event) }
            #endif
        case .nativeStatus(let snapshot):
            guard state == .attached, !closing else { return }
            if snapshot?.version.epoch != nativeStatus?.version.epoch ||
                snapshot?.activeTabID != nativeStatus?.activeTabID {
                cancelAttachmentPaste()
            }
            nativeStatus = snapshot
        case .selectingTab(let tabID):
            selectingTabID = tabID
        case .tabSelectionFailed(let message):
            if state == .attached, !closing { tabSelectionError = message }
        case .takeoverCompleted(let detached):
            takingOver = false
            terminal.scroll(toPosition: 1)
            terminal.requestRedraw()
            takeoverNotice = detached == 0 ? "已接管" : "已接管 · 已分离 \(detached) 台"
            takeoverNoticeTask?.cancel()
            takeoverNoticeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { self?.takeoverNotice = nil }
            }
        case .takeoverFailed(let message):
            takingOver = false
            takeoverError = message
        case .operation(let operation):
            if state == .attached, !closing { operations.append(operation) }
            else { operation.reject() }
        case .closed(let code):
            switch code {
            case 0 where state == .disconnecting:
                state = .idle
            case 0:
                state = .failed("远端终端已结束连接。")
            default:
                state = .failed("远端终端退出（\(code)）。")
            }
            finish()
        case .failed(let error):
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
                #if os(macOS)
                if let self, self.connectionID == currentID, !self.closing {
                    self.terminal.refreshPreeditPosition()
                }
                #endif
                consumed()
            }
        }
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
        operations.removeAll()
        connection = nil
        detachLifetime = nil
    }

    private func resetNativeStatus() {
        nativeStatus = nil
        selectingTabID = nil
        tabSelectionError = nil
    }

    func cancelAttachmentPaste() {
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
                attachmentPasteError = "无法读取剪贴板图片。"
                return true
            }
            uploads = [.screenshot(png)]
        }

        pasteAttachments { uploads }
        return true
    }
    #endif

    func retryPaste() {
        let uploads = failedUploads
        guard !uploads.isEmpty else { return }
        pasteAttachments { uploads }
    }

    func pasteAttachments(_ load: @escaping @MainActor () async throws -> [ClipboardUpload]) {
        guard let connection, state == .attached, !closing else {
            attachmentPasteError = "请先连接 Erhu 会话。"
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
            attachmentPasteError = "粘贴附件需要 macOS 26 或 iOS 26 及更新版本。"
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

    @discardableResult
    func openSPC() -> Bool {
        guard state == .attached, !closing, connection != nil else { return false }
        #if os(macOS)
        terminal.window?.makeFirstResponder(terminal)
        #endif
        sendKey([4])
        return true
    }

    func sendKey(_ bytes: [UInt8]) { connection?.sendInput(Data(bytes)) }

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
        connection?.sendInput(Data(data))
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        // SwiftTerm reports zero when there is no scrollback or the alternate buffer is visible.
        showingScrollback = source.canScroll && position < 1
        #if os(macOS)
        terminal.refreshPreeditPosition()
        #endif
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        if let url = URL(string:request.link),url.isFileURL {reviewPath = url.path}
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard state == .attached, !closing, let text = String(data: content, encoding: .utf8) else { return }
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
