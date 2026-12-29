import SwiftUI
import UserNotifications

extension NativeStatusSnapshot.Activity {
    var reason: String? {
        switch kind {
        case .permission: String(localized: "Permission required")
        case .question: String(localized: "Question")
        case .auth: String(localized: "Sign in required")
        case nil: nil
        }
    }
}

enum WorkspaceAlerts {
    static let key = "erhu.notify.blocked"
    static func shouldNotify(_ row: TerminalTask, since old: TerminalTask?, settings: TaskInbox.Settings?) -> Bool {
        guard let event = row.event, event != old?.event else { return false }
        return settings?.seen != event && settings?.quiet != true
    }
}

struct WorkspaceTasks: View {
    let desk: WorkspaceDesk
    var body: some View {
        let count = TaskInbox.shared.count
        Button {
            desk.tools.show(.tasks)
        } label: {
            Image(systemName: count > 0 ? "checklist.unchecked" : "checklist")
                .foregroundStyle(count > 0 ? Color.orange : Color.primary)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(count)").font(.system(size: 10).bold()).padding(3)
                            .background(.orange, in: Capsule()).foregroundStyle(.black).offset(x: 6, y: -5)
                    }
                }
        }.help("Projects and Tasks").accessibilityLabel("Projects and Tasks")
    }
}

struct TaskAddress: Codable, Hashable, Sendable {
    let instance, session: String
    let tab: UInt64
}

struct TaskRoute: Codable, Hashable, Identifiable {
    var server: UUID
    var address: TaskAddress
    var id: String { "\(server)/\(address.instance)/\(address.tab)" }
}

struct TerminalTask: Decodable, Sendable, Identifiable, Equatable {
    let session, instance, title: String
    let tab, updated: UInt64
    let pane: UInt32
    let process, cwd, output: String?
    let changes: Int?
    let blocks: [ShellBlock]?
    let single: Bool?
    let program: String?
    let activity: NativeStatusSnapshot.Activity?
    let started, generation, transition: UInt64?
    var id: String { "\(instance)/\(tab)" }
    var address: TaskAddress { .init(instance: instance, session: session, tab: tab) }
    var event: String? {
        guard let state = activity?.state, state != .working else { return nil }
        return "\(pane).\(state.rawValue).\(transition ?? generation ?? started ?? 0).\(activity?.kind?.rawValue ?? "")"
    }
    var display: String {
        if !title.isEmpty && !title.hasPrefix("Tab #") { return title }
        return activity?.app ?? process ?? title
    }
    func visible(query: String, unreadOnly: Bool, unread: Bool, inspecting: Bool) -> Bool {
        guard !unreadOnly || unread || inspecting else { return false }
        return FileSearch.matches(
            query,
            [session, display, cwd, status, activity?.message, process]
                .compactMap { $0 }.joined(separator: " "))
    }

    var status: String {
        switch activity?.state {
        case .done: String(localized: "Completed")
        case .blocked: activity?.reason ?? String(localized: "Waiting for Input")
        case .error: String(localized: "Failed")
        case .working: String(localized: "Working")
        case nil: String(localized: "Terminal")
        }
    }
}

final class TaskNotifications: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = TaskNotifications()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions
    {
        [.banner, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let data = response.notification.request.content.userInfo["task"] as? Data,
            let task = try? JSONDecoder().decode(TaskRoute.self, from: data)
        else { return }
        await MainActor.run { TaskInbox.shared.route = task }
    }
}

@MainActor @Observable final class TaskInbox {
    static let shared = TaskInbox()
    struct Settings: Codable {
        var pinned = false
        var muted = false
        var until: Date?
        var seen: String?
        var quiet: Bool { muted || (until ?? .distantPast) > Date() }
    }
    private static let key = "erhu.taskInbox"
    var settings =
        (try? JSONDecoder().decode([String: Settings].self, from: UserDefaults.standard.data(forKey: key) ?? Data()))
        ?? [:]
    {
        didSet {
            if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: Self.key) }
            updateBadge()
        }
    }
    var route: TaskRoute?
    var tasks = [UUID: [TerminalTask]]()
    var failures = [UUID: String]()
    var refresh = 0
    var count = 0
    @ObservationIgnored private var fetching = Set<UUID>()

    @ObservationIgnored private var subscribers = [UUID: Set<UUID>]()
    func subscribe(_ observer: UUID, to servers: Set<UUID>) {
        subscribers[observer] = servers
        prune()
    }
    func unsubscribe(_ observer: UUID) {
        subscribers.removeValue(forKey: observer)
        // Preserve the baseline over transient cancellations (e.g. scene transitions).
        Task { @MainActor in
            await Task.yield()
            self.prune()
        }
    }
    private func prune() {
        let active = Set(subscribers.values.joined())
        guard !active.isEmpty else { return }
        for id in tasks.keys where !active.contains(id) { tasks[id] = nil }
        for id in failures.keys where !active.contains(id) { failures[id] = nil }
        updateBadge()
    }

    func unread(_ id: UUID, _ row: TerminalTask) -> Bool {
        WorkspaceAlerts.shouldNotify(
            row, since: nil, settings: settings[TaskRoute(server: id, address: row.address).id])
    }

    func markAllRead() {
        var updated = settings
        for (server, rows) in tasks {
            for row in rows where row.event != nil {
                updated[TaskRoute(server: server, address: row.address).id, default: .init()].seen = row.event
            }
        }
        settings = updated
    }

    func updateBadge(force: Bool = false) {
        let value = tasks.reduce(0) { n, pair in n + pair.value.filter { unread(pair.key, $0) }.count }
        if value == count && !force { return }
        count = value
        #if os(macOS)
            NSApp.dockTile.badgeLabel = value == 0 ? nil : "\(value)"
        #else
            let enabled = UserDefaults.standard.bool(forKey: WorkspaceAlerts.key)
            if force || enabled {
                Task { try? await UNUserNotificationCenter.current().setBadgeCount(enabled ? value : 0) }
            }
        #endif
    }

    func fetch(_ server: UUID, _ remote: ReviewRemote) async {
        guard fetching.insert(server).inserted else { return }
        defer { fetching.remove(server) }
        do {
            let rows = try await remote.tool("tasks", as: [TerminalTask].self)
            guard !Task.isCancelled else { return }
            let old = tasks[server]
            failures.removeValue(forKey: server)
            if old != rows { tasks[server] = rows }
            updateBadge()
            guard let old, UserDefaults.standard.bool(forKey: WorkspaceAlerts.key) else { return }
            for row in rows {
                let route = TaskRoute(server: server, address: row.address)
                let previous = old.first(where: { $0.id == row.id })
                guard WorkspaceAlerts.shouldNotify(row, since: previous, settings: settings[route.id]) else { continue }
                let message = UNMutableNotificationContent()
                message.title = row.activity?.app ?? "ErhuX"
                message.body = row.session + " · " + row.display + " · " + row.status
                if let data = try? JSONEncoder().encode(route) { message.userInfo = ["task": data] }
                try? await UNUserNotificationCenter.current().add(
                    .init(identifier: route.id, content: message, trigger: nil))
            }
        } catch {
            if !Task.isCancelled { failures[server] = error.localizedDescription }
        }
    }
}

extension ServerCatalog {
    func inspectRemote(_ id: UUID, current: UUID, using session: TerminalSession) -> ReviewRemote? {
        if id == current { return session.reviewRemote }
        guard let saved = server(id), let token = try? saved.profile.token() else { return nil }
        return ReviewRemote(profile: saved.profile, token: token, root: "")
    }
}

struct TaskCenter: View {
    let panel: WorkbenchPanel
    @Environment(ServerCatalog.self) private var catalog
    @AppStorage(WorkspaceAlerts.key) private var notify = false
    @AppStorage("erhu.monitorSaved") private var all = false
    @State private var unreadOnly = false
    @State private var collapsed = Set<String>()
    @State private var expandedProjects = Set<UUID>()
    @State private var detail: TaskRoute?
    @State private var filter = ""
    let inbox = TaskInbox.shared

    private func expanded(_ key: String) -> Binding<Bool> {
        Binding(
            get: { !collapsed.contains(key) },
            set: {
                if $0 { collapsed.remove(key) } else { collapsed.insert(key) }
            })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                WorkbenchFilter(prompt: "Filter tasks", text: $filter)
                Button {
                    unreadOnly.toggle()
                    detail = nil
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: unreadOnly ? "bell.badge.fill" : "bell.badge")
                        Text(inbox.count, format: .number).monospacedDigit()
                    }.padding(.horizontal, 12)
                        #if os(macOS)
                            .frame(minHeight: 34)
                        #else
                            .frame(minHeight: 44)
                        #endif
                        .foregroundStyle(unreadOnly ? WorkspaceTheme.accent : WorkspaceTheme.text)
                        .background(WorkspaceTheme.accent.opacity(unreadOnly ? 0.18 : 0.065), in: Capsule())
                }.buttonStyle(WorkbenchRowStyle()).accessibilityLabel("Unread Only")
                    .accessibilityValue(Text(inbox.count, format: .number)).help("Unread Only")
                    .accessibilityAddTraits(unreadOnly ? .isSelected : [])
                Menu {
                    Toggle("Monitor Saved Servers", isOn: $all)
                    Toggle(
                        "Notify About Tasks",
                        isOn: Binding(
                            get: { notify },
                            set: { enabled in
                                if !enabled {
                                    notify = false
                                    inbox.updateBadge(force: true)
                                    return
                                }
                                Task {
                                    notify =
                                        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [
                                            .alert, .badge,
                                        ])) ?? false
                                    inbox.updateBadge(force: true)
                                    if !notify {
                                        panel.tools.error = String(localized: "Allow notifications in System Settings.")
                                    }
                                }
                            }))
                    Button("Mark All as Read", systemImage: "checkmark.circle") { inbox.markAllRead() }
                        .disabled(inbox.count == 0)
                    Button("Refresh", systemImage: "arrow.clockwise") { inbox.refresh += 1 }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(minWidth: 32, minHeight: 40)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Task Options")
            }.padding(.horizontal, 16).padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if !unreadOnly && filter.isEmpty { projects }
                    ForEach(catalog.servers.filter { all || $0.id == panel.serverID }) { host in
                        sessions(host)
                    }
                }.padding(.horizontal, 12).padding(.bottom, 14)
            }.scrollDismissesKeyboard(.interactively)
        }
    }

    private var projects: some View {
        let binding = expanded("projects")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                section(String(localized: "Workspaces"), expanded: binding)
                Button("Current Directory", systemImage: "folder") {
                    panel.tools.finish {
                        Task { await panel.desk.open(session: panel.session, id: panel.serverID, files: true) }
                    }
                }.font(.callout).buttonStyle(.borderless).help("Current Directory")
            }.padding(.trailing, 10)
            if binding.wrappedValue {
                ForEach(panel.desk.projects) { project in
                    let key = project.id
                    let tabs = project.all.flatMap(\.tabs)
                    HStack(spacing: 4) {
                        Button {
                            if !expandedProjects.insert(key).inserted { expandedProjects.remove(key) }
                        } label: {
                            Image(systemName: expandedProjects.contains(key) ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .frame(width: 28, height: 36)
                        }.accessibilityLabel("Open Files").disabled(tabs.isEmpty)
                            .opacity(tabs.isEmpty ? 0 : 1)
                        Button {
                            panel.visit(.project(project.id))
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: project === panel.desk.current ? "folder.fill" : "folder")
                                    .foregroundStyle(WorkspaceTheme.accent)
                                Text(project.sourceName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(project.active.remote.root).lineLimit(1).truncationMode(.head)
                                    .foregroundStyle(.secondary).font(.caption)
                                Spacer(minLength: 0)
                                if !project.active.changes.isEmpty {
                                    Label("\(project.active.changes.count)", systemImage: "arrow.triangle.branch")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.horizontal, 10).frame(minHeight: 40)
                        }.help(project.active.remote.root)
                    }
                    if expandedProjects.contains(key) {
                        ForEach(Array(Set(tabs)).sorted { $0.path < $1.path }, id: \.self) { tab in
                            Button {
                                panel.visit(.document(project.id, tab))
                            } label: {
                                HStack {
                                    if tab.port > 0 {
                                        Image(systemName: "globe")
                                    } else {
                                        ReviewFileIcon.file(tab.name)
                                    }
                                    Text(verbatim: tab.path).lineLimit(1).truncationMode(.middle)
                                }.padding(.leading, 68).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                            }.help(tab.path)
                        }
                    }
                }
            }
            Divider().padding(.vertical, 7).padding(.horizontal, 8)
        }.buttonStyle(WorkbenchRowStyle())
    }

    private func section(_ title: String, expanded: Binding<Bool>) -> some View {
        Button {
            expanded.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption.bold()).frame(width: 14)
                Text(verbatim: title).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }.foregroundStyle(.secondary).padding(.horizontal, 7).frame(minHeight: 34)
        }.buttonStyle(WorkbenchRowStyle())
    }

    @ViewBuilder private func sessions(_ host: SavedServer) -> some View {
        let rows = inbox.tasks[host.id] ?? []
        let groups = Dictionary(
            grouping: rows.filter {
                $0.visible(
                    query: filter, unreadOnly: unreadOnly, unread: inbox.unread(host.id, $0),
                    inspecting: detail == TaskRoute(server: host.id, address: $0.address))
            }, by: \.session)
        if let message = inbox.failures[host.id] {
            Text(host.displayName + " · " + message).font(.callout).foregroundStyle(.orange)
        } else if inbox.tasks[host.id] == nil {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 80)
        } else if groups.isEmpty {
            ContentUnavailableView(
                unreadOnly && filter.isEmpty ? "All caught up" : "No matches",
                systemImage: unreadOnly ? "checkmark.circle" : "magnifyingglass",
                description: all ? Text(verbatim: host.displayName) : nil)
        }
        ForEach(groups.keys.sorted(), id: \.self) { name in
            let open = expanded(host.id.uuidString + name)
            section(host.displayName + "  /  " + name, expanded: open)
            if open.wrappedValue {
                let sorted = (groups[name] ?? []).sorted { priority($0, host.id) > priority($1, host.id) }
                ForEach(sorted) { row in
                    let route = TaskRoute(server: host.id, address: row.address)
                    TaskLine(task: row, panel: panel, route: route, detail: $detail)
                }
            }
        }
    }
    private func priority(_ row: TerminalTask, _ host: UUID) -> Int {
        if inbox.settings[TaskRoute(server: host, address: row.address).id]?.pinned == true { return 3 }
        if inbox.unread(host, row) { return 2 }
        return row.activity?.state == .working ? 1 : 0
    }
}

private struct TaskLine: View {
    let task: TerminalTask
    let panel: WorkbenchPanel
    let route: TaskRoute
    @Binding var detail: TaskRoute?
    @Environment(ServerCatalog.self) private var catalog
    @State private var result: TerminalTask?
    let inbox = TaskInbox.shared

    private var color: Color {
        switch task.activity?.state {
        case .blocked: .orange
        case .error: .red
        case .working: WorkspaceTheme.accent
        case .done: .green
        case nil: .secondary
        }
    }
    var body: some View {
        let settings = inbox.settings[route.id] ?? .init()
        HStack(spacing: 4) {
            Button {
                detail = detail == route ? nil : route
                inbox.settings[route.id, default: .init()].seen = task.event
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: detail == route ? "chevron.down" : "chevron.right")
                        .font(.caption2.bold()).frame(width: 12).foregroundStyle(.secondary)
                    Image(systemName: settings.pinned ? "pin.fill" : settings.quiet ? "bell.slash" : "terminal")
                        .foregroundStyle(color).frame(width: 32, height: 32)
                        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(task.display).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            if inbox.unread(route.server, task) { Circle().fill(.blue).frame(width: 7, height: 7) }
                            Spacer(minLength: 0)
                        }
                        HStack {
                            Text(task.activity?.message ?? task.cwd ?? task.session).lineLimit(1)
                                .truncationMode(task.activity?.message == nil ? .head : .tail)
                                .help(task.activity?.message ?? task.cwd ?? task.session)
                            Spacer(minLength: 0)
                            if let start = task.started, start > 0 {
                                let date = Date(timeIntervalSince1970: Double(start) / 1000)
                                if task.activity?.state == .working {
                                    Text(date, style: .timer).fixedSize()
                                } else if task.updated >= start {
                                    Text("\((task.updated - start) / 1000)s")
                                }
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Text(task.status).foregroundStyle(color).font(.caption.weight(.medium))
                        .lineLimit(1).padding(.vertical, 3).padding(.horizontal, 8)
                        .background(color.opacity(0.1), in: Capsule())
                }.padding(.horizontal, 8).frame(minHeight: 52).contentShape(Rectangle())
            }.buttonStyle(WorkbenchRowStyle()).help("Show Task Output")
            Menu {
                Button(settings.pinned ? "Unpin" : "Pin") { inbox.settings[route.id, default: .init()].pinned.toggle() }
                Button(settings.muted ? "Unmute" : "Mute") { inbox.settings[route.id, default: .init()].muted.toggle() }
                Button((settings.until ?? .distantPast) > Date() ? "End Snooze" : "Snooze for One Hour") {
                    inbox.settings[route.id, default: .init()].until =
                        (settings.until ?? .distantPast) > Date() ? nil : Date().addingTimeInterval(3600)
                }
                if let path = task.cwd {
                    Button("Copy Path", systemImage: "doc.on.doc") { TerminalSession.copyText(path) }
                }
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 28, minHeight: 38)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Task Options").help("Task Options")
            Button("Go to Task", systemImage: "arrow.up.right") {
                panel.tools.finish { inbox.route = route }
            }.labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle()).help("Go to Task")
        }.padding(.trailing, 6)
        if detail == route {
            VStack(alignment: .leading, spacing: 6) {
                if let result {
                    if let count = result.changes { Text("Changed files · \(count)") }
                    Text(result.output?.suffix(1800).description ?? "—").font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else if panel.tools.error == nil {
                    ProgressView().controlSize(.small)
                }
            }.padding(12).background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 9))
                .task(id: task.updated) {
                    do {
                        let remote = catalog.inspectRemote(route.server, current: panel.serverID, using: panel.session)
                        guard let remote else { throw ErhuError.disconnected }
                        result = try await remote.tool("taskDetail", route.address, as: TerminalTask.self)
                    } catch { if !Task.isCancelled { panel.tools.error = error.localizedDescription } }
                }
        }
    }
}
