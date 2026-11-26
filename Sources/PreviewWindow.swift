#if os(macOS)
import AppKit
import SwiftUI

@MainActor
final class PreviewWindow: NSObject, NSWindowDelegate {
    private static var openWindows: [UUID: PreviewWindow] = [:]
    private let operation: RemoteOperation
    private let window: NSWindow
    private var updates: Task<Void, Never>?

    private init(page: PreviewPage, serverName: String, operation: RemoteOperation) {
        self.operation = operation
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 630),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.title = "\(operation.offer.displayName) · \(serverName)"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 430, height: 300)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: BrowserWindowContent(page: page))
        window.center()
    }

    static func show(page: PreviewPage, serverName: String, operation: RemoteOperation) {
        if let existing = openWindows[operation.id] {
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let preview = PreviewWindow(page: page, serverName: serverName, operation: operation)
        openWindows[operation.id] = preview
        preview.window.makeKeyAndOrderFront(nil)
        preview.updates = Task { [weak preview] in
            for await update in operation.updates {
                guard !Task.isCancelled else { return }
                if case .failed(let error) = update {
                    preview?.showFailure(error)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            preview?.window.close()
        }
    }

    func windowWillClose(_ notification: Notification) {
        updates?.cancel()
        operation.cancel()
        // Release WebKit even when AppKit retains the closing window during its animation.
        window.contentView = nil
        Self.openWindows.removeValue(forKey: operation.id)
    }

    private func showFailure(_ message: String) {
        window.contentView = NSHostingView(rootView:
            ContentUnavailableView("预览已结束", systemImage: "safari", description: Text(message))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WorkspaceTheme.terminal)
                .preferredColorScheme(.dark)
        )
    }
}

private struct BrowserWindowContent: View {
    let page: PreviewPage

    var body: some View {
        PreviewWebView(page: page)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if #available(macOS 26, *) {
                    Color.clear
                        .glassEffect(.regular, in: Rectangle())
                        .overlay(WorkspaceTheme.terminal.opacity(0.34))
                        .ignoresSafeArea()
                } else {
                    WorkspaceTheme.terminal.ignoresSafeArea()
                }
            }
            .preferredColorScheme(.dark)
    }
}
#endif
