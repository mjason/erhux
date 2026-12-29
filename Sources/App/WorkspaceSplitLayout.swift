import SwiftUI

/// Sidebar sections that stay visible alongside the live terminal shell.
enum WorkspaceSidebarTab: String, CaseIterable, Identifiable {
    case files
    case changes
    case ports

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: String(localized: "Files")
        case .changes: String(localized: "Changes")
        case .ports: String(localized: "Ports")
        }
    }

    var systemImage: String {
        switch self {
        case .files: "folder"
        case .changes: "plus.forwardslash.minus"
        case .ports: "network"
        }
    }
}

struct WorkspaceGeometry: Equatable {
    var sidebar: CGFloat = 0
    var terminal: CGFloat
    var inspector: CGFloat = 0
    var drawer = false
    var coversTerminal = false
    var drawerWithInspector = false

    init(width: CGFloat, cell: CGFloat, showSidebar: Bool, showInspector: Bool,
         sidebarWidth: CGFloat, ratio: CGFloat, maximized: Bool) {
        let minimum = max(440, cell * 60 + 22)  // 10 pt gutters on both sides, plus rounding
        let canSplit = width >= minimum + 340
        drawerWithInspector = width < minimum + 340 + 204
        let wantsSidebar = showSidebar && !maximized
        let preferred = min(max(sidebarWidth, 204), 380)
        // Changing inspector visibility must never let the file list squeeze either pane.
        let room = width - minimum - (showInspector ? 340 : 0)
        drawer = wantsSidebar && (room < 204 || width < 880)
        sidebar = !wantsSidebar ? 0 : drawer ? min(300, width * 0.86) : min(room, preferred)
        let available = width - (drawer ? 0 : sidebar)
        coversTerminal = showInspector && (!canSplit || maximized)
        inspector = !showInspector ? 0 : coversTerminal ? width : min(available - minimum, max(340, available * ratio))
        terminal = coversTerminal ? width : max(0, available - inspector)
    }
}

struct WorkspaceSplitContainer<Sidebar: View, Terminal: View, Inspector: View>: View {
    @Bindable var desk: WorkspaceDesk
    let cell: CGFloat
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let terminal: () -> Terminal
    @ViewBuilder let inspector: () -> Inspector

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let box = WorkspaceGeometry(width: width, cell: cell, showSidebar: desk.sidebar,
                                        showInspector: desk.inspector, sidebarWidth: desk.sidebarWidth,
                                        ratio: desk.ratio, maximized: desk.maximized)
            ZStack(alignment: .leading) {
                // Keep this subtree in place across rotations, split changes and overlays.
                terminal()
                    .frame(width: box.terminal, height: geo.size.height)
                    .clipped()
                    .opacity(box.coversTerminal ? 0 : 1)
                    .allowsHitTesting(!box.coversTerminal)
                    .accessibilityHidden(box.coversTerminal)
                    .offset(x: box.drawer ? 0 : box.sidebar)
                if box.inspector > 0 {
                    inspector()
                        .frame(width: box.inspector, height: geo.size.height)
                        .clipped()
                        .offset(x: width - box.inspector)
                    if !box.coversTerminal {
                        WorkspaceDivider(vertical: true, reset: { desk.ratio = 0.43 }) { distance in
                            let total = box.inspector + box.terminal
                            desk.ratio = min(0.68, max(0.22, (box.inspector - distance) / total))
                        }.offset(x: width - box.inspector - 0.5)
                    }
                }
                if box.sidebar > 0 {
                    if box.drawer {
                        Color.black.opacity(0.38).onTapGesture { desk.sidebar = false }
                    }
                    sidebar().frame(width: box.sidebar, height: geo.size.height).clipped()
                    if !box.drawer {
                        WorkspaceDivider(vertical: true, reset: { desk.sidebarWidth = 224 }) {
                            desk.sidebarWidth = min(380, max(204, box.sidebar + $0))
                        }.offset(x: box.sidebar - 0.5)
                    }
                }
            }
            .frame(width: width, height: geo.size.height, alignment: .leading)
            .onChange(of: box, initial: true) { _, value in
                desk.drawer = value.drawer
                desk.drawerWithInspector = value.drawerWithInspector
                desk.covered = value.coversTerminal
            }
        }
    }
}

struct WorkspaceDivider: View {
    let vertical: Bool
    let reset: () -> Void
    let commit: (CGFloat) -> Void
    @GestureState private var drag: CGFloat = 0

    var body: some View {
        Rectangle().fill(.white.opacity(0.09))
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .overlay {
                Rectangle().fill(WorkspaceTheme.accent.opacity(drag == 0 ? 0 : 0.92))
                    .frame(width: vertical ? 2 : nil, height: vertical ? nil : 2)
                    .offset(x: vertical ? drag : 0, y: vertical ? 0 : drag)
                    .allowsHitTesting(false)
            }
            .overlay {
                Color.clear.frame(width: vertical ? 14 : nil, height: vertical ? nil : 14)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                        .updating($drag) { value, state, _ in
                            state = vertical ? value.translation.width : value.translation.height
                        }.onEnded { commit(vertical ? $0.translation.width : $0.translation.height) })
                    .onTapGesture(count: 2, perform: reset)
                    #if os(macOS)
                    .onHover { inside in
                        if inside { (vertical ? NSCursor.resizeLeftRight : .resizeUpDown).push() }
                        else { NSCursor.pop() }
                    }
                    #endif
            }
            .accessibilityLabel("Resize Pane")
            .accessibilityAdjustableAction { commit($0 == .increment ? 24 : -24) }
            .zIndex(2)
    }
}
