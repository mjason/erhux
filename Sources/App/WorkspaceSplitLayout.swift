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

/// Reusable wide-screen split container keeping the terminal shell visible when opening
/// the file tree / ports sidebar or a side-by-side code/diff/web inspector.
/// Narrow viewports (iPhone / compact windows) fall back to full-screen switching.
struct WorkspaceSplitContainer<Sidebar: View, Terminal: View, Inspector: View>: View {
    @Binding var showSidebar: Bool
    @Binding var showInspector: Bool
    @Binding var sidebarWidth: CGFloat
    @Binding var inspectorRatio: CGFloat

    let minSplitWidth: CGFloat
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let terminal: () -> Terminal
    @ViewBuilder let inspector: () -> Inspector

    init(
        showSidebar: Binding<Bool>,
        showInspector: Binding<Bool>,
        sidebarWidth: Binding<CGFloat> = .constant(256),
        inspectorRatio: Binding<CGFloat> = .constant(0.46),
        minSplitWidth: CGFloat = 960,
        @ViewBuilder sidebar: @escaping () -> Sidebar,
        @ViewBuilder terminal: @escaping () -> Terminal,
        @ViewBuilder inspector: @escaping () -> Inspector
    ) {
        _showSidebar = showSidebar
        _showInspector = showInspector
        _sidebarWidth = sidebarWidth
        _inspectorRatio = inspectorRatio
        self.minSplitWidth = minSplitWidth
        self.sidebar = sidebar
        self.terminal = terminal
        self.inspector = inspector
    }

    var body: some View {
        GeometryReader { geo in
            let canSplit = geo.size.width >= minSplitWidth
            if canSplit {
                HStack(spacing: 0) {
                    if showSidebar {
                        sidebar()
                            .frame(width: min(max(sidebarWidth, 200), 380))
                        splitHandle { delta in
                            sidebarWidth = min(max(sidebarWidth + delta, 200), 380)
                        }
                    }

                    let remaining = geo.size.width - (showSidebar ? min(max(sidebarWidth, 200), 380) + 1 : 0)
                    terminal()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showInspector {
                        let inspectorWidth = min(max(remaining * inspectorRatio, 320), remaining * 0.65)
                        splitHandle { delta in
                            guard remaining > 0 else { return }
                            let next = (inspectorWidth - delta) / remaining
                            inspectorRatio = min(max(next, 0.28), 0.65)
                        }
                        inspector()
                            .frame(width: inspectorWidth)
                            .frame(maxHeight: .infinity)
                    }
                }
            } else {
                ZStack(alignment: .leading) {
                    if showInspector {
                        inspector()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        terminal()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if showSidebar {
                        Color.black.opacity(0.45)
                            .ignoresSafeArea()
                            .onTapGesture { showSidebar = false }
                        sidebar()
                            .frame(width: min(geo.size.width * 0.82, 300))
                            .transition(.move(edge: .leading))
                    }
                }
            }
        }
    }

    private func splitHandle(onDelta: @escaping (CGFloat) -> Void) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.10))
            .frame(width: 1)
            .overlay(
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in onDelta(value.translation.width) }
                    )
            )
    }
}
