import SwiftUI

struct ReviewTabs: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsWindows
    let store: ReviewStore
    let select: (ReviewTab) -> Void
    let close: (Set<ReviewTab>) -> Void
    let requestDelete: (ReviewNode) -> Void
    @State private var viewportWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let names = Dictionary(grouping: store.tabs, by: \.name)
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 1) {
                        ForEach(store.tabs, id: \.self) { tab in
                            ReviewTabButton(
                                groupID: store.groupID, tab: tab, qualifier: tab.qualifier(among: names[tab.name] ?? []),
                                pinned: store.pinned.contains(tab), selected: store.currentTab == tab, dirty: store.isDirty(tab),
                                select: { select(tab) }, close: { close([tab]) }
                            )
                            .modifier(TabDropEdge(type: TabMovement.document, scroll: { after in
                                guard let index = store.tabs.firstIndex(of: tab) else { return }
                                let next = index + (after ? 1 : -1)
                                if store.tabs.indices.contains(next) { proxy.scrollTo(store.tabs[next]) }
                            }, dropped: { after in
                                guard let project = store.workspace, let drag = TabMovement.documentDrag,
                                      let source = project.all.first(where: { $0.groupID == drag.group }) else { return false }
                                TabMovement.documentDrag = nil
                                return project.move(drag.tab, from: source, to: store, anchor: tab, after: after)
                            }))
                            .reviewPathMenu(
                                tab.port == 0 ? tab.path : nil, store: store,
                                onDelete: store.base == "last" || store.changes[tab.path] == "D" ? nil : {
                                    requestDelete(ReviewNode(id: tab.path, dir: false))
                                }
                            ) {
                                Button(store.pinned.contains(tab) ? "Unpin Tab" : "Pin Tab",
                                       systemImage: store.pinned.contains(tab) ? "pin.slash" : "pin") { store.togglePin(tab) }
                                if let index = store.tabs.firstIndex(of: tab) {
                                    if index > 0, store.pinned.contains(tab) == store.pinned.contains(store.tabs[index - 1]) {
                                        let anchor = store.tabs[index - 1]
                                        Button("Move Left", systemImage: "arrow.left") {
                                            store.move(tab, relativeTo: anchor, after: false)
                                        }
                                    }
                                    if index + 1 < store.tabs.count, store.pinned.contains(tab) == store.pinned.contains(store.tabs[index + 1]) {
                                        let anchor = store.tabs[index + 1]
                                        Button("Move Right", systemImage: "arrow.right") {
                                            store.move(tab, relativeTo: anchor, after: true)
                                        }
                                    }
                                }
                                if supportsWindows {
                                    Button("Move to New Window", systemImage: "macwindow.badge.plus") {
                                        WorkspaceWindow(source: store, tab: tab)?.request(openWindow)
                                    }
                                }
                                if let project = store.workspace {
                                    if let other = project.groups.first(where: { $0 !== store }) {
                                        Button("Move to Other Group", systemImage: "rectangle.2.swap") {
                                            _ = project.move(tab, from: store, to: other)
                                        }
                                    } else if store.tabs.count > 1 {
                                        if project.canStack {
                                            Button("Split Below", systemImage: "rectangle.split.1x2") {
                                                _ = project.move(tab, from: store, to: store, edge: .bottom)
                                            }
                                        }
                                        if project.canTile {
                                            Button("Split Right", systemImage: "rectangle.split.2x1") {
                                                _ = project.move(tab, from: store, to: store, edge: .right)
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Button("Close Tab", systemImage: "xmark") { close([tab]) }.disabled(store.pinned.contains(tab))
                                if store.tabs.count > 1 {
                                    Button("Close Other Tabs", systemImage: "rectangle.stack.minus") {
                                        close(Set(store.tabs).subtracting([tab]))
                                    }
                                    Button("Close All Tabs", systemImage: "xmark.square") { close(Set(store.tabs)) }
                                }
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: store.currentTab, initial: true) { old, tab in
                    guard let tab else { return }
                    withAnimation(old == nil || reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        proxy.scrollTo(tab)
                    }
                }
                .onChange(of: store.tabs) { _, _ in
                    if let tab = store.currentTab { proxy.scrollTo(tab) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
                .task(id: viewportWidth) {
                    // Rotation can restore the old scroll offset during its transition.
                    guard viewportWidth > 0 else { return }
                    do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
                    if let tab = store.currentTab { proxy.scrollTo(tab) }
                }
            }
            if store.tabs.count > 1 {
                Menu {
                    ForEach(store.tabs, id: \.self) { tab in
                        Button {
                            select(tab)
                        } label: {
                            Label(tab.path, systemImage: store.isDirty(tab) ? "circle.fill"
                                : store.currentTab == tab ? "checkmark" : "doc")
                        }
                    }
                    Divider()
                    Button("Close All Tabs", systemImage: "xmark.square") { close(Set(store.tabs)) }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: ReviewMetrics.hit, height: ReviewMetrics.hit)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Open Files").help("Open Files")
            }
        }
        .frame(height: 48)
        .disabled(store.saving)
    }
}

private struct ReviewTabButton: View {
    let groupID: UUID
    let tab: ReviewTab
    let qualifier: String?
    let pinned: Bool
    let selected: Bool
    let dirty: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false
    @State private var hoveringClose = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 6) {
                    if tab.port == 0 {
                        ReviewFileIcon.file(tab.name)
                    } else {
                        Image(systemName: "globe").foregroundStyle(ReviewMetrics.accent)
                    }
                    Text(tab.name)
                        .font(.system(size: 14, weight: selected ? .medium : .regular))
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(Color.white.opacity(selected ? 0.95 : 0.7))
                    if let qualifier {
                        Text(qualifier).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.head).frame(maxWidth: 86)
                    }
                }
                .padding(.leading, 13)
                .frame(maxWidth: qualifier == nil ? 183 : 230, alignment: .leading)
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceRowStyle())
            .accessibilityLabel(dirty ? String(localized: "\(tab.path), unsaved") : tab.path)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(tab.path)
            .tabHandle(TabMovement.document, select: select) {
                TabMovement.documentDrag = (groupID, tab)
            }

            Button(action: close) {
                if pinned {
                    Image(systemName: "pin.fill").font(.caption).foregroundStyle(dirty ? Color.orange : WorkspaceTheme.accent)
                } else if dirty && !hoveringClose {
                    Circle().fill(ReviewMetrics.accent).frame(width: 8, height: 8)
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .disabled(pinned)
            .accessibilityHidden(pinned)
            .buttonStyle(ReviewTabCloseStyle(hovering: hoveringClose, emphasized: selected || hovering))
            .onHover { hoveringClose = $0 }
            .help("Close \(tab.path)").accessibilityLabel("Close \(tab.path)")
        }
        .background(selected ? Color(white: 0.075) : .white.opacity(hovering ? 0.05 : 0), ignoresSafeAreaEdges: [])
        .overlay(alignment: .top) {
            if selected { Rectangle().fill(ReviewMetrics.accent).frame(height: 2) }
        }
        .onHover { hovering = $0 }
    }
}

private struct ReviewTabCloseStyle: ButtonStyle {
    let hovering: Bool
    let emphasized: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .foregroundStyle(.white.opacity(pressed || hovering ? 1 : emphasized ? 0.78 : 0.45))
            .frame(width: 20, height: 20)
            .background(.white.opacity(pressed ? 0.22 : hovering ? 0.12 : 0), in: Circle())
            .frame(width: ReviewMetrics.hit, height: 44)
            .contentShape(Rectangle())
    }
}

#if os(macOS)
// SwiftUI can defer validating the Commands menu until it is opened.
// Resolve keystrokes against the review pane in the key window immediately.
struct ReviewTabKeys: NSViewRepresentable {
    let tabs: ReviewTabContext?

    final class KeyView: NSView {
        var tabs: ReviewTabContext?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let window = self?.window, window.isKeyWindow, window === event.window,
                      window.attachedSheet == nil, let tabs = self?.tabs,
                      let shortcut = TerminalTabShortcut(event: event), let tab = tabs.tab(for: shortcut)
                else { return event }
                tabs.select(tab)
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.tabs = tabs }
}
#endif
