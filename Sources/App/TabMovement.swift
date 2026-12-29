import SwiftUI
import UniformTypeIdentifiers

// Only export a short-lived local handle. No text or URL representation that
// might be accepted by the shell, WebKit, or an external drop destination.
enum TabMovement {
    static let terminal = UTType(exportedAs: "dev.erhux.terminal-tab")
    static let document = UTType(exportedAs: "dev.erhux.review-tab")

    struct Terminal {
        let owner: UUID
        let epoch: UInt64
        let id: UInt64
    }

    @MainActor static var terminalDrag: Terminal?
    @MainActor static var documentDrag: (group: UUID, tab: ReviewTab)?

    #if os(iOS)
    static func provider(_ type: UTType) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { completion in
            completion(Data([1]), nil)
            return nil
        }
        return provider
    }
    #endif
}

struct TabDropEdge: ViewModifier {
    let type: UTType
    let scroll: (Bool) -> Void
    let dropped: (Bool) -> Bool
    @State private var width: CGFloat = 0
    @State private var after: Bool?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay(alignment: after == true ? .trailing : .leading) {
                if after != nil {
                    Capsule().fill(WorkspaceTheme.accent).frame(width: 3).padding(.vertical, 4)
                        .allowsHitTesting(false)
                }
            }
            #if os(macOS)
            .overlay {
                LocalTabTarget(type: type, tab: true) { point in
                    let next = point.map { $0.x >= width / 2 }
                    if next != after { after = next }
                } commit: { point in
                    _ = dropped(point.x >= width / 2)
                }
            }
            #else
            .onDrop(of: [type], delegate: EdgeDelegate(width: width, after: $after, dropped: dropped))
            #endif
            .task(id: after) {
                guard let after else { return }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                scroll(after)
            }
    }

    #if os(iOS)
    private struct EdgeDelegate: DropDelegate {
        let width: CGFloat
        @Binding var after: Bool?
        let dropped: (Bool) -> Bool

        func dropUpdated(info: DropInfo) -> DropProposal? {
            let side = info.location.x >= width / 2
            if after != side { after = side }
            return DropProposal(operation: .move)
        }

        func dropExited(info: DropInfo) { after = nil }

        func performDrop(info: DropInfo) -> Bool {
            after = nil
            return dropped(info.location.x >= width / 2)
        }
    }
    #endif
}

extension Array where Element: Equatable {
    mutating func moveTab(_ tab: Element, relativeTo anchor: Element, after: Bool) {
        guard tab != anchor, let source = firstIndex(of: tab), let target = firstIndex(of: anchor) else { return }
        let destination = target + (after ? 1 : 0) - (source < target ? 1 : 0)
        guard source != destination else { return }
        insert(remove(at: source), at: destination)
    }
}

extension View {
    @ViewBuilder func tabHandle(_ type: UTType, select: @escaping () -> Void, start: @escaping () -> Void) -> some View {
        #if os(macOS)
        overlay { LocalTabHandle(type: type, select: select, start: start) }
        #else
        onDrag {
            start()
            return TabMovement.provider(type)
        }
        #endif
    }
}

#if os(macOS)
/// An in-process drag never offers a pasteboard item to the terminal, WebKit
/// or a different app. NSView coordinates also work across detached windows.
struct LocalTabTarget: NSViewRepresentable {
    let type: UTType
    let tab: Bool
    let hover: (CGPoint?) -> Void
    let commit: (CGPoint) -> Void

    final class Target: NSView {
        static let targets = NSHashTable<Target>.weakObjects()
        var actions: LocalTabTarget?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { Self.targets.add(self) } else { Self.targets.remove(self) }
        }

        static func match(_ type: UTType, at point: CGPoint) -> (Target, CGPoint)? {
            let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
            var zone: (Target, CGPoint)?
            for view in targets.allObjects {
                guard let window = view.window, window.windowNumber == number,
                      view.actions?.type == type, !view.isHiddenOrHasHiddenAncestor else { continue }
                let local = view.convert(window.convertPoint(fromScreen: point), from: nil)
                guard view.bounds.contains(local), view.visibleRect.contains(local) else { continue }
                if view.actions?.tab == true { return (view, local) }
                zone = (view, local)
            }
            return zone
        }
    }

    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) { view.actions = context.environment.isEnabled ? self : nil }
}

private struct LocalTabHandle: NSViewRepresentable {
    let type: UTType
    let select: () -> Void
    let start: () -> Void

    final class Handle: NSView {
        var actions: LocalTabHandle?
        private var down: CGPoint?
        private weak var target: LocalTabTarget.Target?
        private var escape: Any?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard actions != nil, let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            cancel()
            down = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let down, let actions else { return }
            if escape == nil {
                let delta = event.locationInWindow
                guard hypot(delta.x - down.x, delta.y - down.y) >= 4 else { return }
                actions.start()
                NSCursor.closedHand.push()
                escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] key in
                    if key.keyCode == 53 { self?.cancel(); return nil }
                    return key
                }
            }
            let hit = destination(event)
            if target !== hit?.0 {
                target?.actions?.hover(nil)
                target = hit?.0
            }
            if let (view, point) = hit { view.actions?.hover(point) }
        }

        private func destination(_ event: NSEvent) -> (LocalTabTarget.Target, CGPoint)? {
            guard let window, let actions else { return nil }
            return LocalTabTarget.Target.match(actions.type, at: window.convertPoint(toScreen: event.locationInWindow))
        }

        override func mouseUp(with event: NSEvent) {
            guard down != nil else { return }
            defer { cancel() }
            if escape != nil {
                if let (view, point) = destination(event) { view.actions?.commit(point) }
            } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
                actions?.select()
            }
        }

        func cancel() {
            down = nil
            guard let escape else { return }
            NSEvent.removeMonitor(escape)
            self.escape = nil
            NSCursor.pop()
            target?.actions?.hover(nil)
            target = nil
            TabMovement.terminalDrag = nil
            TabMovement.documentDrag = nil
        }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.actions = context.environment.isEnabled ? self : nil }
    static func dismantleNSView(_ view: Handle, coordinator: ()) { view.cancel() }
}
#endif
