import Foundation
import Observation

/// A workspace is owned by one terminal window. Attached projects keep separate
/// documents, even when two worktrees contain the same relative paths.
@Observable @MainActor
final class WorkspaceDesk {
    let feedback = WorkspaceFeedback()
    let tools = WorkbenchTools()
    let splitTerminal = TerminalPair()
    weak var primary: TerminalSession?
    var pendingWeb: WebConsent?
    var handoffRequest: WorkspaceHandoff?
    var projects = [WorkspaceProject]()
    var current: WorkspaceProject?
    var sidebar = false
    var inspector = false
    var maximized = false
    var drawer = false
    var drawerWithInspector = false
    var covered = false
    var terminalFocus = true
    var shortcutsPaused = false
    var failure: String?
    var busy = false
    var sidebarWidth: CGFloat = 224
    var ratio: CGFloat = 0.43
    var section = WorkspaceSidebarTab.files
    var session: TerminalSession? {
        if splitTerminal.focusedSecond, let second = splitTerminal.second { return second }
        return primary
    }

    func terminal(for target: VoiceTarget?) -> TerminalSession? {
        guard let target else { return nil }
        return [primary, splitTerminal.second].compactMap { $0 }.first { $0.connectionID == target.connection }
    }

    func owner(of client: String?) -> TerminalSession? {
        guard let client, !client.isEmpty else { return nil }
        return [primary, splitTerminal.second].compactMap { $0 }.first {
            $0.state == .attached && $0.clientName == client
        }
    }

    private var preferSecondary = false

    func nextOperation() -> (TerminalSession, RemoteOperation)? {
        let pair = preferSecondary ? [splitTerminal.second, primary] : [primary, splitTerminal.second]
        for case let source? in pair {
            if let operation = source.dequeueOperation() {
                preferSecondary = source === primary
                return (source, operation)
            }
        }
        return nil
    }
    @ObservationIgnored private var request = UUID()

    func terminal() {
        terminalFocus = true
        if covered { inspector = false; maximized = false }
        if drawer { sidebar = false }
    }

    func focus(_ group: ReviewStore) {
        guard let project = group.workspace, project.groups.contains(where: { $0 === group }) else { return }
        select(project)
        project.active = group
        terminalFocus = false
        inspector = true
        if drawer || drawerWithInspector { sidebar = false }
        session?.closeSPC()
        session?.closeMonitor()
    }

    func toggleInspector() {
        if inspector {
            inspector = false
            maximized = false
            terminalFocus = true
        } else if let current {
            focus(current.active)
            if current.active.tabs.isEmpty { sidebar = true }
        }
    }

    func select(_ item: WorkspaceProject) {
        if item !== current {
            persist()
            current = item
            sidebarWidth = item.savedWidth
            ratio = item.savedRatio
            section = item.active.onlyChanges ? .changes : .files
        }
    }

    enum SwitchState { case ready, drafts, saving, detached }

    var switchState: SwitchState {
        if projects.contains(where: { !$0.detached.isEmpty }) { return .detached }
        if projects.contains(where: { $0.all.contains(where: \.saving) }) { return .saving }
        return projects.contains(where: \.uncommitted) ? .drafts : .ready
    }

    // Use the normal compare-and-save path for each original tab, including
    // drafts parked in the background. Never reset after a failed save.
    func saveBeforeSwitch(save: @MainActor (ReviewStore) async -> Void = { await $0.save() }) async -> Bool {
        guard switchState == .drafts else { return switchState == .ready }
        for group in projects.flatMap(\.all) where group.hasDrafts {
            let selected = group.currentTab
            for tab in group.tabs where group.isDirty(tab) {
                guard !group.saving, !Task.isCancelled else { return false }
                group.select(tab)
                guard group.currentTab == tab, group.editing else { return false }
                await save(group)
                guard !group.isDirty(tab), !group.saving else {
                    failure = group.error ?? String(localized: "Finish editing before switching sessions.")
                    return false
                }
            }
            if let selected { group.select(selected) }
        }
        return switchState == .ready
    }

    func persist() {
        guard let current else { return }
        current.savedWidth = sidebarWidth
        current.savedRatio = ratio
        current.persist()
    }

    func open(session: TerminalSession, id: UUID, target: TerminalLinkTarget? = nil,
              projectRoot: String? = nil, files: Bool = false, prepareOnly: Bool = false) async {
        guard var remote = session.reviewRemote else { return }
        if session !== splitTerminal.second { primary = session }
        let generation = UUID()
        request = generation
        busy = true
        failure = nil
        defer { if request == generation { busy = false } }
        let origin = session.voiceTarget
        let sessionName = session.nativeStatus?.session ?? session.name
        do {
            var resolved: ReviewRemote.ResolvedPath?
            if case .remotePath(let path, _, _) = target {
                resolved = try await remote.resolvePath(path)
            } else if let projectRoot {
                resolved = try await remote.resolvePath(projectRoot)
            }
            if let resolved { remote.root = resolved.root }
            let info = try JSONDecoder().decode(ReviewStore.Project.self, from: await remote.fetch("open"))
            guard !Task.isCancelled, generation == request, origin == session.voiceTarget else { return }
            let key = WorkspaceProject.key(id, sessionName, info.root)
            let existing = projects.first { $0.key == key }
            let item = existing ?? WorkspaceProject(key: key, remote: remote, info: info)
            if existing == nil {
                // Load the tree before publishing the project. Otherwise the empty
                // tab strip can overwrite its saved layout while the RPC is pending.
                await item.active.refresh(treeOnly: true)
                guard !Task.isCancelled, request == generation, origin == session.voiceTarget else { return }
                item.desk = self
                projects.append(item)
            }
            item.rebind(remote, info: info)
            select(item)
            if files { sidebar = true; maximized = false }
            if existing == nil {
                item.restore()
                if target == nil && !item.active.changes.isEmpty { section = .changes }
            }
            guard request == generation, current === item, origin == session.voiceTarget else { return }
            if case .localPort(let port, let route, let original) = target {
                guard original.scheme?.lowercased() == "http" else {
                    throw ErhuError.server(String(localized: "Use an HTTP development server for this preview."))
                }
                item.openPort(port, route: route)
            } else if let resolved, case .remotePath(_, let start, let end) = target {
                section = .files
                item.active.onlyChanges = false
                if resolved.dir {
                    sidebar = true
                    await item.active.reveal(resolved.path, directory: true)
                } else {
                    let group = item.openFile(resolved.path, diff: false)
                    group.requestLines(start ?? resolved.line, end ?? resolved.endLine)
                    await group.reveal(resolved.path, directory: false)
                }
            } else if !files && !prepareOnly {
                focus(item.active)
                if item.active.tabs.isEmpty { sidebar = true }
            }
        } catch {
            if request == generation && !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    // Re-register linked roots after the first snapshot on the new connection.
    // Do not replay open(): the user may be typing in the terminal with both panels hidden.
    func reconnect(_ session: TerminalSession, id: UUID) async {
        guard let remote = session.reviewRemote, let client = remote.client, !client.isEmpty else { return }
        let name = session.nativeStatus?.session ?? session.name
        let connection = session.connectionID
        for item in projects where item === current || !item.detached.isEmpty {
            let original = item.active.remote.client
            guard owner(of: original) == nil, !Task.isCancelled else { continue }
            let root = item.active.remote.root
            guard item.key == WorkspaceProject.key(id, name, root) else { continue }
            do {
                var linked = remote
                linked.root = try await remote.resolvePath(root).root
                guard linked.root == root else { throw ErhuError.invalidFrame }
                let info = try JSONDecoder().decode(ReviewStore.Project.self, from: await linked.fetch("open"))
                guard !Task.isCancelled, session.connectionID == connection, session.clientName == client,
                      info.root == root, item.active.remote.client == original else { return }
                item.rebind(linked, info: info)
            } catch {
                if !Task.isCancelled, item === current, session.connectionID == connection {
                    failure = error.localizedDescription
                }
            }
        }
    }

    func cancelOpening() { request = UUID(); busy = false }
}

@Observable @MainActor
final class WorkspaceProject: Identifiable {
    nonisolated let id = UUID()
    let key: String
    weak var desk: WorkspaceDesk?
    var groups: [ReviewStore]
    var detached = [ReviewStore]()
    var all: [ReviewStore] { groups + detached }
    var active: ReviewStore
    var stacked = true
    var split: CGFloat = 0.5
    var savedWidth: CGFloat = 224
    var savedRatio: CGFloat = 0.43
    let transfer = WorkspaceTransfers()
    var clipboard: ReviewClipboard?
    var ports: [ReviewRemote.DetectedPort] = []
    var portalError: String?
    @ObservationIgnored var watchedBefore = false
    @ObservationIgnored var watchID: UUID?
    @ObservationIgnored var queued: WorkspaceWatchEvent?
    @ObservationIgnored var updates: Task<Void, Never>?
    var paired = false
    var canStack = false
    var canTile = false
    var sourceName: String { (active.remote.root as NSString).lastPathComponent }
    var uncommitted: Bool { all.contains { $0.hasDrafts } }

    static func key(_ server: UUID, _ session: String, _ root: String) -> String {
        "erhu.workspace.2." + (try! JSONEncoder().encode([server.uuidString, session, root])).base64EncodedString()
    }

    init(key: String, remote: ReviewRemote, info: ReviewStore.Project) {
        self.key = key
        let group = ReviewStore(remote: remote)
        group.project = info
        group.remote.root = info.root
        groups = [group]
        active = group
        group.workspace = self
    }

    func rebind(_ remote: ReviewRemote, info: ReviewStore.Project) {
        for group in all {
            group.project = info
            group.remote = remote
            group.remote.root = info.root
        }
    }

    func newGroup() -> ReviewStore {
        let group = ReviewStore(remote: active.remote)
        group.workspace = self
        group.project = active.project
        group.base = active.base
        group.snapshot = active.snapshot
        group.syncTree(from: active)
        return group
    }

    // A selection from the main explorer brings a detached tab home. Never
    // open a second writable copy of a document that is already in a window.
    private func home(for tab: ReviewTab) -> ReviewStore {
        if let group = groups.first(where: { $0.tabs.contains(tab) }) { return group }
        if let other = detached.first(where: { $0.tabs.contains(tab) }),
           !move(tab, from: other, to: active) { return other }
        return active
    }

    @discardableResult func openFile(_ path: String, diff: Bool) -> ReviewStore {
        let group = home(for: ReviewTab(path))
        desk?.focus(group)
        group.open(path, preferDiff: diff)
        return group
    }

    func openPort(_ port: UInt16, route: String = "/") {
        guard port > 0 else { return }
        let group = home(for: ReviewTab(port: port))
        desk?.focus(group)
        group.dev(port, route: route)
    }

    enum Drop { case center, right, bottom }
    func move(_ tab: ReviewTab, from source: ReviewStore, to target: ReviewStore,
              edge: Drop = .center, anchor: ReviewTab? = nil, after: Bool = false) -> Bool {
        guard source.workspace === self, target.workspace === self, !source.saving, !target.saving,
              all.contains(where: { $0 === source }), all.contains(where: { $0 === target }),
              source.tabs.contains(tab), anchor.map(target.tabs.contains) ?? true else { return false }
        var destination = target
        if edge != .center {
            guard groups.count == 1, groups.first === target,
                  edge == .bottom ? canStack : canTile, source !== target || source.tabs.count > 1 else { return false }
            stacked = edge == .bottom
            split = 0.5
            destination = newGroup()
            groups.append(destination)
        }
        if source !== destination {
            guard !destination.tabs.contains(tab) else { return false }
            source.transfer(tab, to: destination)
            collapse(source)
            if groups.contains(where: { $0 === destination }) { desk?.focus(destination) }
        }
        if let anchor { destination.move(tab, relativeTo: anchor, after: after) }
        return true
    }

    func collapse(_ group: ReviewStore) {
        guard group.tabs.isEmpty else { return }
        if groups.count == 2 {
            groups.removeAll { $0 === group }
            if active === group { active = groups[0] }
        }
    }

    struct Layout: Codable, Equatable {
        struct Group: Codable, Equatable {
            var tabs: [ReviewTab]
            var selected: ReviewTab?
            var modes: [ReviewMode]
            var pinned: [ReviewTab]?
        }
        var groups: [Group]
        var index: Int
        var stacked: Bool
        var split: CGFloat
        var sidebar: CGFloat
        var ratio: CGFloat
    }

    var layout: Layout {
        var list = groups.map { $0.savedGroup }
        for group in detached {
            let extra = group.savedGroup
            list[0].tabs += extra.tabs
            list[0].modes += extra.modes
            list[0].pinned = (list[0].pinned ?? []) + (extra.pinned ?? [])
        }
        let owner = desk?.current === self ? desk : nil
        return Layout(groups: list, index: groups.firstIndex(where: { $0 === active }) ?? 0, stacked: stacked,
                      split: split, sidebar: owner?.sidebarWidth ?? savedWidth, ratio: owner?.ratio ?? savedRatio)
    }

    func persist() {
        if let data = try? JSONEncoder().encode(layout) { UserDefaults.standard.set(data, forKey: key) }
    }

    func restore() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(Layout.self, from: data), !saved.groups.isEmpty else { return }
        apply(saved)
    }

    func apply(_ saved: Layout, prepare: ((Int, ReviewStore) -> Void)? = nil) {
        stacked = saved.stacked
        split = max(0.2, min(0.8, saved.split))
        desk?.ratio = min(max(saved.ratio, 0.22), 0.68)
        desk?.sidebarWidth = min(max(saved.sidebar, 204), 380)
        var seen = Set<ReviewTab>()
        for (index, group) in saved.groups.prefix(2).enumerated() {
            let entries = zip(group.tabs, group.modes).filter { seen.insert($0.0).inserted }
            guard !entries.isEmpty else { continue }
            let store = groups[0].tabs.isEmpty ? groups[0] : newGroup()
            prepare?(index, store)
            store.restore(.init(tabs: entries.map(\.0), selected: group.selected, modes: entries.map(\.1), pinned: group.pinned))
            guard !store.tabs.isEmpty else { continue }
            if store !== groups[0] { groups.append(store) }
            if saved.index == index { active = store }
        }
    }
}
