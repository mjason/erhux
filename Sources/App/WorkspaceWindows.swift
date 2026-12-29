import SwiftUI

/// WindowGroup receives only an opaque ID. A pending handoff commits when the
/// destination is actually on screen and never opens a second terminal.
@MainActor
final class WorkspaceWindow {
    static let scene = "workspace-document"
    private static var pending = [UUID: WorkspaceWindow]()

    let desk: WorkspaceDesk
    let project: WorkspaceProject
    let group: ReviewStore
    let source: ReviewStore
    let tab: ReviewTab
    var id: UUID { group.groupID }

    init?(source: ReviewStore, tab: ReviewTab) {
        guard let project = source.workspace, let desk = project.desk, source.tabs.contains(tab) else { return nil }
        self.project = project
        self.desk = desk
        self.source = source
        self.tab = tab
        group = project.newGroup()
    }

    func request(_ open: OpenWindowAction) {
        Self.pending[id] = self
        open(id: Self.scene, value: id)
        let key = id
        Task {
            try? await Task.sleep(for: .seconds(12))
            Self.pending[key] = nil
        }
    }

    static func take(_ key: UUID?) -> WorkspaceWindow? {
        guard let key, let window = pending.removeValue(forKey: key), window.attach() else { return nil }
        return window
    }

    func attach() -> Bool {
        guard !project.detached.contains(where: { $0 === group }) else { return false }
        project.detached.append(group)
        guard project.move(tab, from: source, to: group) else {
            project.detached.removeAll { $0 === group }
            return false
        }
        project.persist()
        return true
    }

    func returnTabs() {
        guard project.detached.contains(where: { $0 === group }) else { return }
        if group.saving || project.active.saving {
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                returnTabs()
            }
            return
        }
        let destination = project.active
        let current = destination.currentTab
        for item in group.tabs { group.transfer(item, to: destination) }
        if let current { destination.select(current) }
        project.detached.removeAll { $0 === group }
        project.persist()
    }
}

struct WorkspaceWindowView: View {
    let id: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var window: WorkspaceWindow?

    var body: some View {
        Group {
            if let window {
                let store = window.group
                ReviewView(store: store, desk: window.desk, standalone: true)
                    .modifier(DocumentDropZone(group: store))
                    .modifier(TransferControls(transfer: window.project.transfer, standalone: store))
                    .navigationTitle(store.file)
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Return to Workspace", systemImage: "rectangle.arrowtriangle.2.outward") {
                                window.returnTabs()
                                dismiss()
                            }.labelStyle(.iconOnly).disabled(store.saving).help("Return to Workspace")
                        }
                    }
                    .modifier(WindowTabShortcuts(store: store))
                    .onChange(of: store.tabs) { _, tabs in
                        window.project.persist()
                        if tabs.isEmpty { dismiss() }
                    }
            } else { ProgressView() }
        }
        .onAppear {
            if window == nil {
                window = WorkspaceWindow.take(id)
                if window == nil { dismiss() }
            }
        }
        .onDisappear { window?.returnTabs() }
        .preferredColorScheme(.dark)
    }
}

private struct WindowTabShortcuts: ViewModifier {
    let store: ReviewStore
    func body(content: Content) -> some View {
        let context = ReviewTabContext(tabs: store.tabs, current: store.currentTab, select: store.select)
        content.focusedSceneValue(\.reviewTabs, store.saving ? nil : context)
            #if os(macOS)
            .background(ReviewTabKeys(tabs: store.saving ? nil : context))
            #endif
    }
}
