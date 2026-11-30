#if os(macOS)
import AppKit
import Carbon
import OSLog

@MainActor
final class SPCInputSource: NSObject {
    private static let logger = Logger(subsystem: "dev.erhux.client", category: "SPCInputSource")

    private weak var terminal: NSView?
    private var scope: Data?
    private var saved: (context: NSTextInputContext, id: String)?
    private var focusWatch: Task<Void, Never>?

    init(terminal: NSView) {
        self.terminal = terminal
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillTerminate(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
    }

    private var hasKeyboardFocus: Bool {
        guard let terminal, let window = terminal.window else { return false }
        return NSApp.isActive && window.isKeyWindow && window.firstResponder === terminal
    }

    func handle(_ event: InputMethodEvent) {
        switch event.action {
        case .restore:
            if scope == event.scope { reset() }
        case .ascii:
            guard scope != event.scope else { return }
            restore()
            scope = event.scope
            guard hasKeyboardFocus, let context = terminal?.inputContext,
                  let previous = context.selectedKeyboardInputSource,
                  let ascii = Self.asciiInputSource(), previous != ascii,
                  context.keyboardInputSources?.contains(ascii) == true else { return }

            saved = (context, previous)
            context.selectedKeyboardInputSource = ascii
            Self.logger.notice("SPC selected an ASCII input source")
            // A window can remain key while another view becomes its first responder.
            focusWatch = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(60)) }
                    catch { return }
                    guard let self else { return }
                    if !self.hasKeyboardFocus {
                        self.restore()
                        return
                    }
                }
            }
        }
    }

    @objc func reset() {
        restore()
        scope = nil
    }

    private func restore() {
        focusWatch?.cancel()
        focusWatch = nil
        guard let saved else { return }
        self.saved = nil
        if saved.context.keyboardInputSources?.contains(saved.id) == true {
            saved.context.selectedKeyboardInputSource = saved.id
            Self.logger.notice("SPC restored the previous input source")
        }
    }

    @objc private func windowLostFocus(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === terminal?.window {
            restore()
        }
    }

    @objc private func applicationWillTerminate(_ notification: Notification) {
        reset()
    }

    private static func asciiInputSource() -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue(),
              let reference = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(reference).takeUnretainedValue() as String
    }
}
#endif
