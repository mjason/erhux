import SwiftUI

struct WorkspaceHandoff: Identifiable, Codable, Sendable {
    struct Position: Codable, Sendable {
        let index: Int
        let path: String
        let mode: ReviewMode
        let position: ReviewStore.Position
    }
    struct Pending: Codable, Sendable {
        let title, state: String
        let address: TaskAddress
    }
    struct Forget: Encodable {
        let project: String
        let time: UInt64
    }
    var id: String { "\(time)/\(project)" }
    var time: UInt64 = 0
    let project: String
    let address: TaskAddress
    var layout: WorkspaceProject.Layout
    var positions: [Position] = []
    var routes: [UInt16: String] = [:]
    var bases: [String] = []
    var pending: [Pending] = []
    var drafts: [String] = []
    var voice: String?
    var sidebar = false
    var inspector = false
    var maximized = false
    var section = ""
    var second: UInt64?
    var secondFont: CGFloat?
    var focusedSecond: Bool?
    var splitMaximized: Bool?
    var font: CGFloat?
    var stacked = false
    var ratio = 0.5

    static func pathOnly(_ route: String) -> String {
        guard route.hasPrefix("/"), !route.hasPrefix("//") else { return "/" }
        let path = route.prefix(while: { $0 != "?" && $0 != "#" })
        return path.contains("\\") ? "/" : String(path)
    }

    @MainActor static func capture(_ panel: WorkbenchPanel, includeDrafts: Bool) async throws -> Self {
        let desk = panel.desk
        guard let project = desk.current, let target = panel.session.voiceTarget else { throw ErhuError.disconnected }
        let remote = project.active.remote
        let tasks = try await remote.tool("tasks", as: [TerminalTask].self)
        guard let active = tasks.first(where: { $0.session == target.session && $0.tab == target.tab }),
            panel.session.voiceTarget == target, project === desk.current
        else { throw ErhuError.disconnected }
        var state = Self(project: remote.root, address: active.address, layout: project.layout)
        for (index, group) in project.groups.enumerated() {
            var positions = group.positions
            if let live = group.capturePosition?() { positions[group.file, default: [:]][group.mode] = live }
            for tab in group.tabs {
                for (mode, pos) in positions[tab.path] ?? [:] {
                    state.positions.append(.init(index: index, path: tab.path, mode: mode, position: pos))
                }
                if tab.port > 0 {
                    let route =
                        group.browsers[tab]?.web.url?.path(percentEncoded: true) ?? group.routes[tab.port] ?? "/"
                    state.routes[tab.port] = pathOnly(route)
                }
            }
            state.bases.append(group.base)
        }
        state.sidebar = desk.sidebar
        state.inspector = desk.inspector
        state.maximized = desk.maximized
        state.section = desk.section.rawValue
        state.font = panel.session.terminal.font.pointSize
        if let second = desk.splitTerminal.second {
            let mate = second === panel.session ? desk.primary : second
            if mate?.nativeStatus?.session == active.session {
                state.focusedSecond = second === panel.session
                state.splitMaximized = desk.splitTerminal.maximized
                state.second = mate?.nativeStatus?.activeTabID
                state.secondFont = mate?.terminal.font.pointSize
                state.stacked = desk.splitTerminal.stacked
                state.ratio = desk.splitTerminal.ratio
            }
        }
        state.pending = tasks.compactMap { row in
            guard let phase = row.activity?.state, phase != .done else { return nil }
            return Pending(title: row.display, state: row.status, address: row.address)
        }
        if includeDrafts {
            state.drafts = panel.session.followUps.items.filter { $0.target == target }.map(\.text)
            if panel.voice.target == target && panel.voice.phase == .minimized { state.voice = panel.voice.text }
        }
        return state
    }

    @MainActor func restore(_ panel: WorkbenchPanel) async throws {
        let desk = panel.desk
        let primary = desk.primary ?? panel.session
        guard let remote = primary.reviewRemote, let status = primary.nativeStatus, status.session == address.session,
            !desk.projects.contains(where: { $0.uncommitted || !$0.detached.isEmpty }),
            !layout.groups.isEmpty, panel.voice.phase == .idle || voice == nil
        else {
            throw ErhuError.server(
                String(localized: "Open the same session and finish edits or detached windows first."))
        }
        _ = try await remote.tool("taskDetail", address, as: TerminalTask.self)
        guard primary.nativeStatus?.version.epoch == status.version.epoch else { throw ErhuError.disconnected }
        let mate = second.flatMap { next in
            status.tabs.contains(where: { $0.id == next && next != address.tab }) ? next : nil
        }
        let right = focusedSecond == true && mate != nil
        let leftID = right ? (mate ?? address.tab) : address.tab
        desk.splitTerminal.close()
        primary.followUps.pause()
        if status.activeTabID != leftID {
            primary.selectTab(leftID, epoch: status.version.epoch)
            for _ in 0..<60 {
                if primary.voiceTarget?.tab == leftID { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard let current = primary.voiceTarget, current.tab == leftID, current.epoch == status.version.epoch else {
            throw ErhuError.server(String(localized: "Task no longer available"))
        }
        await desk.open(session: primary, id: panel.serverID, projectRoot: project, prepareOnly: true)
        guard let owner = desk.current, owner.active.remote.root == project, !owner.uncommitted,
            owner.detached.isEmpty, current == primary.voiceTarget
        else { throw ErhuError.disconnected }
        let fresh = owner.newGroup()
        for group in owner.groups {
            group.pending?.cancel()
            for page in group.browsers.values { page.stop() }
        }
        owner.groups = [fresh]
        owner.active = fresh
        owner.apply(layout) { index, group in
            for item in positions where item.index == index && item.position.y.isFinite && item.position.y >= 0 {
                group.positions[item.path, default: [:]][item.mode] = item.position
            }
            group.routes = routes.mapValues(Self.pathOnly)
            if bases.indices.contains(index) { group.base = bases[index] }
        }
        // The base is already installed above. Passing it as a base change clears
        // every saved scroll position and can open the first changed file.
        for group in owner.groups {
            await group.refresh(reset: true)
            if let tab = group.currentTab, tab.port == 0,
                let saved = layout.groups.first(where: { $0.tabs.contains(tab) }),
                let index = saved.tabs.firstIndex(of: tab), saved.modes.indices.contains(index)
            {
                let mode = saved.modes[index]
                if group.modes.contains(mode), mode != group.mode { group.show(mode) }
            }
        }
        if let file = owner.active.currentTab, file.port == 0 { await owner.active.reveal(file.path, directory: false) }
        desk.sidebar = sidebar && !(inspector && desk.drawerWithInspector)
        desk.inspector = inspector
        desk.maximized = maximized
        desk.terminalFocus = !inspector
        desk.section = WorkspaceSidebarTab(rawValue: section) ?? .files
        guard primary.voiceTarget == current, owner === desk.current else { throw ErhuError.disconnected }
        if let size = right ? secondFont : font { TerminalPair.resize(primary, to: size) }
        var destination = primary
        if let mate {
            let pair = desk.splitTerminal
            pair.ratio = min(0.72, max(0.28, ratio))
            let rightID = right ? address.tab : mate
            pair.open(rightID, below: stacked, primary: primary)
            guard let secondary = pair.second else { throw ErhuError.disconnected }
            if let size = right ? font : secondFont { TerminalPair.resize(secondary, to: size) }
            for _ in 0..<100 where pair.waiting != nil && pair.failure == nil {
                guard pair.second === secondary, primary.voiceTarget == current else { throw ErhuError.disconnected }
                pair.attached(secondary)
                try await Task.sleep(for: .milliseconds(100))
            }
            guard secondary.voiceTarget?.tab == rightID, pair.second === secondary else {
                throw ErhuError.server(String(localized: "Task no longer available"))
            }
            pair.focus(right, primary: primary)
            pair.maximized = splitMaximized ?? false
            if right { destination = secondary }
            #if os(macOS)
                if !inspector { destination.terminal.window?.makeFirstResponder(destination.terminal) }
            #endif
        }
        guard let target = destination.voiceTarget, target.tab == address.tab,
            target.session == address.session, primary.voiceTarget == current
        else { throw ErhuError.disconnected }
        for text in drafts
        where !destination.followUps.items.contains(where: { $0.text == text && $0.target == target }) {
            destination.followUps.append(text, to: target)
        }
        if let voice { panel.voice.continueDraft(voice, in: target) }
        desk.persist()
    }
}

struct HandoffPanel: View {
    let panel: WorkbenchPanel
    @State private var rows = [WorkspaceHandoff]()
    @State private var include = false
    @State private var busy = false
    @State private var selected: WorkspaceHandoff?
    @State private var saved = false
    @State private var removing: WorkspaceHandoff?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Include voice draft and queued text", isOn: $include).toggleStyle(.switch)
                Text(
                    "Anyone with access to this server can restore the saved layout for 24 hours or until the service restarts. URL queries, cookies and unsaved file contents are excluded."
                )
                .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Save for Another Device", systemImage: "square.and.arrow.up") {
                        perform { remote in
                            let state = try await WorkspaceHandoff.capture(panel, includeDrafts: include)
                            guard let scoped = panel.desk.current?.active.remote else { throw ErhuError.disconnected }
                            _ = try await scoped.tool("saveHandoff", state, as: WorkbenchResult.self)
                            saved = true
                            include = false
                            rows = try await remote.tool("handoffs", as: [WorkspaceHandoff].self)
                        }
                    }.workbenchPrimary().disabled(panel.desk.current == nil)
                    if saved { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh() }.labelStyle(.iconOnly).buttonStyle(
                        WorkbenchIconStyle()
                    ).help("Refresh")
                }
                if rows.isEmpty && !busy && panel.tools.error == nil {
                    ContentUnavailableView("No saved workspaces", systemImage: "rectangle.on.rectangle")
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label((row.project as NSString).lastPathComponent, systemImage: "folder.fill").bold()
                            Text(verbatim: row.address.session).foregroundStyle(.secondary)
                            Spacer()
                            Text(Date(timeIntervalSince1970: Double(row.time) / 1000), style: .relative).font(.caption)
                        }
                        Text(verbatim: row.project).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .truncationMode(.head)
                        ForEach(row.pending, id: \.address) { task in
                            Button {
                                panel.tools.finish {
                                    TaskInbox.shared.route = TaskRoute(server: panel.serverID, address: task.address)
                                }
                            } label: {
                                Label(task.title + " · " + task.state, systemImage: "arrow.up.right")
                            }.buttonStyle(.plain)
                        }
                        HStack {
                            Label("\(row.layout.groups.flatMap(\.tabs).count)", systemImage: "doc.on.doc")
                            if row.voice != nil || !row.drafts.isEmpty { Image(systemName: "waveform") }
                            Spacer()
                            Button("Delete", systemImage: "trash", role: .destructive) { removing = row }
                                .labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle()).help("Delete")
                            Button("Restore Workspace") { selected = row }
                        }
                    }.padding(14).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
                }
            }.workbenchActions().padding(.horizontal, 16).padding(.bottom, 16)
        }.onAppear(perform: refresh).disabled(busy)
            .confirmationDialog(
                "Remove saved workspace?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing
            ) { row in
                Button("Delete", role: .destructive) {
                    perform { remote in
                        rows = try await remote.tool(
                            "forgetHandoff", WorkspaceHandoff.Forget(project: row.project, time: row.time),
                            as: [WorkspaceHandoff].self)
                        saved = false
                    }
                }
            } message: { row in
                Text(verbatim: row.project)
            }
            .confirmationDialog(
                "Restore saved tabs and layout?",
                isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
                titleVisibility: .visible, presenting: selected
            ) { row in
                Button("Restore Workspace") {
                    perform { remote in
                        if row.address.session != panel.session.nativeStatus?.session {
                            guard !panel.desk.projects.contains(where: { $0.uncommitted || !$0.detached.isEmpty }),
                                panel.voice.phase == .idle
                            else {
                                throw ErhuError.server(String(localized: "Finish editing before switching sessions."))
                            }
                            _ = try await remote.tool("taskDetail", row.address, as: TerminalTask.self)
                            panel.tools.finish { panel.desk.handoffRequest = row }
                        } else {
                            try await row.restore(panel)
                            panel.tools.presented = false
                        }
                    }
                }
            } message: { row in
                Text(verbatim: row.project)
            }
    }
    private func refresh() {
        perform { remote in rows = try await remote.tool("handoffs", as: [WorkspaceHandoff].self) }
    }
    private func perform(_ operation: @escaping @MainActor (ReviewRemote) async throws -> Void) {
        guard let remote = panel.session.reviewRemote else { return }
        busy = true
        panel.tools.error = nil
        Task {
            defer { busy = false }
            do { try await operation(remote) } catch { panel.tools.error = error.localizedDescription }
        }
    }
}
