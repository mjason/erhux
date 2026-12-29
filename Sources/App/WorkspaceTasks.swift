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
        WorkspaceAlerts.shouldNotify(row, since: nil, settings: settings[TaskRoute(server: id, address: row.address).id])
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
            HStack(spacing: 14) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter tasks", text: $filter).textFieldStyle(.plain)
                Button {
                    unreadOnly.toggle()
                } label: {
                    Label("\(inbox.count)", systemImage: unreadOnly ? "bell.badge.fill" : "bell.badge")
                }.accessibilityLabel("Unread Only").buttonStyle(.bordered)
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
                    Button("Mark All as Read") {
                        for (id, rows) in inbox.tasks {
                            for row in rows where row.event != nil {
                                inbox.settings[TaskRoute(server: id, address: row.address).id, default: .init()].seen =
                                    row.event
                            }
                        }
                    }
                    Button("Refresh") { inbox.refresh += 1 }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(minWidth: 32, minHeight: 40)
                }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Task Options")
            }.padding(.horizontal, 18).frame(minHeight: 52)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !unreadOnly && filter.isEmpty {
                        DisclosureGroup("Workspaces", isExpanded: expanded("projects")) {
                            Button("Current Directory", systemImage: "folder") {
                                panel.tools.finish {
                                    Task {
                                        await panel.desk.open(session: panel.session, id: panel.serverID, files: true)
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 7)
                            ForEach(panel.desk.projects) { p in
                                DisclosureGroup {
                                    ForEach(p.all, id: \.selfIdentifier) { group in
                                        ForEach(group.tabs, id: \.self) { tab in
                                            Button(tab.name, systemImage: tab.port > 0 ? "globe" : "doc") {
                                                panel.visit(.document(p.id, tab))
                                            }.padding(.vertical, 7)
                                        }
                                    }
                                } label: {
                                    Button {
                                        panel.visit(.project(p.id))
                                    } label: {
                                        HStack {
                                            Label(
                                                p.sourceName,
                                                systemImage: p === panel.desk.current ? "folder.fill" : "folder")
                                            Text(p.active.remote.root).lineLimit(1).truncationMode(.head)
                                                .foregroundStyle(.secondary).font(.caption)
                                            Spacer(minLength: 0)
                                            Label(
                                                "\(p.active.changes.count)",
                                                systemImage: "point.3.connected.trianglepath.dotted")
                                        }.contentShape(Rectangle())
                                    }.padding(.vertical, 6)
                                }
                            }
                        }.buttonStyle(.plain)
                        Divider()
                    }
                    ForEach(catalog.servers.filter { all || $0.id == panel.serverID }) { host in
                        let rows = inbox.tasks[host.id] ?? []
                        let groups = Dictionary(
                            grouping: rows.filter {
                                (!unreadOnly || inbox.unread(host.id, $0))
                                    && FileSearch.matches(
                                        filter,
                                        [$0.session, $0.display, $0.cwd ?? "", $0.status].joined(separator: " "))
                            }, by: \.session)
                        if let message = inbox.failures[host.id] {
                            Text(host.displayName + " · " + message).font(.callout).foregroundStyle(.orange)
                        }
                        if groups.isEmpty {
                            Text(host.displayName + " · " + String(localized: "No matches")).foregroundStyle(.secondary)
                        }
                        ForEach(groups.keys.sorted(), id: \.self) { name in
                            DisclosureGroup(isExpanded: expanded(host.id.uuidString + name)) {
                                let sorted = (groups[name] ?? []).sorted {
                                    priority($0, host.id) > priority($1, host.id)
                                }
                                ForEach(sorted) { row in
                                    let route = TaskRoute(server: host.id, address: row.address)
                                    TaskLine(task: row, panel: panel, route: route, detail: $detail)
                                }
                            } label: {
                                Label(host.displayName + "  /  " + name, systemImage: "server.rack").font(.headline)
                            }
                        }
                    }
                }.padding(18)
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
        HStack(spacing: 10) {
            Button {
                detail = detail == route ? nil : route
                inbox.settings[route.id, default: .init()].seen = task.event
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: settings.pinned ? "pin.fill" : settings.quiet ? "bell.slash" : "terminal")
                        .foregroundStyle(color).frame(width: 20)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(task.display).font(.body.bold()).lineLimit(1).truncationMode(.middle)
                            if inbox.unread(route.server, task) { Circle().fill(.blue).frame(width: 7, height: 7) }
                            Spacer(minLength: 0)
                            Text(task.status).foregroundStyle(color).font(.callout)
                        }
                        HStack {
                            Text(task.activity?.message ?? task.cwd ?? task.session).lineLimit(1).truncationMode(.head)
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
                }.frame(minHeight: 46).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
                Button(settings.pinned ? "Unpin" : "Pin") { inbox.settings[route.id, default: .init()].pinned.toggle() }
                Button(settings.muted ? "Unmute" : "Mute") { inbox.settings[route.id, default: .init()].muted.toggle() }
                Button((settings.until ?? .distantPast) > Date() ? "End Snooze" : "Snooze for One Hour") {
                    inbox.settings[route.id, default: .init()].until =
                        (settings.until ?? .distantPast) > Date() ? nil : Date().addingTimeInterval(3600)
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 38)
            }
            .menuStyle(.borderlessButton).fixedSize()
            Button("Go to Task", systemImage: "arrow.up.right") {
                panel.tools.finish { inbox.route = route }
            }.labelStyle(.iconOnly).buttonStyle(.bordered).help("Go to Task")
        }.padding(.vertical, 4)
        if detail == route {
            VStack(alignment: .leading, spacing: 6) {
                if let result {
                    if let count = result.changes { Text("Changed files · \(count)") }
                    Text(result.output?.suffix(1800).description ?? "—").font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ProgressView()
                }
            }.padding(12).background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 9))
                .task(id: task.updated) {
                    do {
                        let remote = catalog.inspectRemote(route.server, current: panel.serverID, using: panel.session)
                        result = try await remote?.tool("taskDetail", route.address, as: TerminalTask.self)
                    } catch { if !Task.isCancelled { panel.tools.error = error.localizedDescription } }
                }
        }
    }
}

extension ReviewStore {
    fileprivate var selfIdentifier: ObjectIdentifier { ObjectIdentifier(self) }
}
