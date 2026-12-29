import SwiftUI

struct WorkbenchResult: Decodable, Sendable {
    let message: String
}

extension ReviewRemote {
    func tool<Payload: Encodable & Sendable, Output: Decodable & Sendable>(
        _ action: String, _ payload: Payload, as result: Output.Type
    ) async throws -> Output {
        let body = try JSONEncoder().encode(payload)
        let data = try await fetch("tools", action, replacement: body)
        try Task.checkCancellation()
        return try JSONDecoder().decode(result, from: data)
    }

    func tool<Output: Decodable & Sendable>(_ action: String, as result: Output.Type) async throws -> Output {
        try await tool(action, [String: String](), as: result)
    }
}

enum WorkbenchPage: String, CaseIterable, Identifiable, Hashable {
    case open, recent, grep, actions, handoff, commands, runs, git, history, drafts, tasks
    var id: String { rawValue }
    var name: String {
        switch self {
        case .open: String(localized: "Quick Open")
        case .recent: String(localized: "Recently Used")
        case .grep: String(localized: "Find in Project")
        case .tasks: String(localized: "Projects and Tasks")
        case .drafts: String(localized: "Follow-up Queue")
        case .history: String(localized: "Agent History")
        case .git: String(localized: "Source Control")
        case .runs: String(localized: "Parallel Tasks")
        case .commands: String(localized: "Command History")
        case .handoff: String(localized: "Continue on Another Device")
        case .actions: String(localized: "Commands")
        }
    }
    var icon: String {
        switch self {
        case .open: "magnifyingglass"
        case .recent: "clock"
        case .grep: "text.magnifyingglass"
        case .tasks: "checklist"
        case .drafts: "text.badge.plus"
        case .history: "clock.arrow.circlepath"
        case .git: "arrow.triangle.branch"
        case .runs: "square.stack.3d.up"
        case .commands: "terminal"
        case .handoff: "rectangle.on.rectangle"
        case .actions: "command"
        }
    }
}

enum WorkbenchTarget: Hashable {
    case terminal(String, UInt64, UInt64)
    case document(UUID, ReviewTab)
    case project(UUID)
    case tool(WorkbenchPage)
    case action(String)
    case location(String, Int?)
    case conversation(AgentHistory.Record)
}

@MainActor @Observable
final class WorkbenchTools {
    var presented = false
    var page = WorkbenchPage.open
    var historyItem: AgentHistory.Record?
    var recent = [WorkbenchTarget]()
    var error: String?
    var afterDismiss: (() -> Void)?
    func remember(_ target: WorkbenchTarget) {
        recent.removeAll { $0 == target }
        recent.insert(target, at: 0)
        recent = Array(recent.prefix(60))
    }
    func show(_ page: WorkbenchPage) {
        error = nil
        self.page = page
        presented = true
    }
    func finish(_ action: @escaping () -> Void) {
        afterDismiss = action
        presented = false
    }
}

private struct ToolsKey: FocusedValueKey {
    typealias Value = WorkbenchTools
}

extension FocusedValues {
    var workbenchTools: WorkbenchTools? {
        get { self[ToolsKey.self] }
        set { self[ToolsKey.self] = newValue }
    }
}

struct WorkbenchCommands: Commands {
    @FocusedValue(\.workbenchTools) private var tools
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            item(.open).keyboardShortcut("p")
            item(.recent).keyboardShortcut("e")
            item(.grep).keyboardShortcut("f", modifiers: [.command, .shift])
            item(.actions).keyboardShortcut("p", modifiers: [.command, .shift])
        }
    }
    private func item(_ page: WorkbenchPage) -> some View {
        Button(page.name, systemImage: page.icon) { tools?.show(page) }.disabled(tools == nil)
    }
}

struct WorkbenchPresentation: ViewModifier {
    let desk: WorkspaceDesk
    let session: TerminalSession
    let serverID: UUID
    let voice: VoiceInput
    func body(content: Content) -> some View {
        @Bindable var tools = desk.tools
        content.focusedSceneValue(
            \.workbenchTools, session.state == .attached && !voice.panelVisible && !tools.presented ? tools : nil
        )
        .sheet(
            isPresented: $tools.presented,
            onDismiss: {
                let next = tools.afterDismiss
                tools.afterDismiss = nil
                next?()
            }
        ) {
            WorkbenchPanel(desk: desk, session: session, serverID: serverID, voice: voice)
        }
    }
}

struct WorkbenchPanel: View {
    let desk: WorkspaceDesk
    let session: TerminalSession
    let serverID: UUID
    let voice: VoiceInput
    var tools: WorkbenchTools { desk.tools }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(WorkbenchPage.allCases) { page in
                        Button(page.name, systemImage: page.icon) { tools.show(page) }
                    }
                } label: {
                    Label(tools.page.name, systemImage: tools.page.icon).font(.headline)
                }.menuStyle(.borderlessButton).fixedSize()
                Spacer()
                if let project = desk.current {
                    Text(project.sourceName).font(.callout).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Button("Done") { tools.presented = false }
                    .keyboardShortcut(.cancelAction).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
            }.padding(.horizontal, 16).padding(.vertical, 4)
            Divider()
            if let note = tools.error { Text(note).font(.caption).foregroundStyle(.orange).padding(8) }
            Group {
                switch tools.page {
                case .tasks: TaskCenter(panel: self)
                case .drafts: DraftQueuePanel(panel: self)
                case .history: AgentHistoryPanel(panel: self)
                case .git: RepositoryPanel(panel: self)
                case .runs: ParallelPanel(panel: self)
                case .commands: CommandHistoryPanel(panel: self)
                case .handoff: HandoffPanel(panel: self)
                case .open, .recent, .actions, .grep:
                    WorkspacePalette(panel: self, page: tools.page)
                }
            }.id(tools.page).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        #if os(macOS)
            .frame(width: 700, height: 530)
        #else
            .presentationDetents([.large])
        #endif
        #if os(macOS)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
        #endif
        .preferredColorScheme(.dark)
        .task {
            if desk.current == nil {
                await desk.open(session: session, id: serverID, prepareOnly: true)
                if let error = desk.failure {
                    desk.failure = nil
                    tools.error = error
                }
            }
        }
    }

    func visit(_ target: WorkbenchTarget) {
        if case .conversation(let record) = target {
            tools.historyItem = record
            tools.show(.history)
            return
        }
        if case .tool(let page) = target {
            tools.show(page)
            return
        }
        tools.finish {
            switch target {
            case .terminal(let name, let epoch, let id):
                guard let status = session.keyboardTabStatus, status.version.epoch == epoch, status.session == name,
                    status.tabs.contains(where: { $0.id == id })
                else { return }
                desk.terminal()
                session.chooseTab(id, epoch: epoch)
            case .location(let path, let number):
                guard let project = desk.current else { return }
                let store = project.openFile(path, diff: false)
                if let number { store.requestLines(number, number) }
                Task { await store.reveal(path, directory: false) }
            case .document(let projectID, let tab):
                guard let project = desk.projects.first(where: { $0.id == projectID }) else { return }
                Task {
                    if project !== desk.current || session.clientName != project.active.remote.client {
                        await desk.open(
                            session: session, id: serverID, projectRoot: project.active.remote.root, prepareOnly: true)
                        guard desk.current === project, session.clientName == project.active.remote.client else {
                            return
                        }
                    }
                    if let group = project.groups.first(where: { $0.tabs.contains(tab) }) {
                        desk.focus(group)
                        if group.currentTab != tab { group.select(tab) }
                    } else if tab.port > 0 {
                        project.openPort(tab.port)
                    } else {
                        project.openFile(tab.path, diff: false)
                    }
                }
            case .project(let id):
                guard let p = desk.projects.first(where: { $0.id == id }) else { return }
                Task { await desk.open(session: session, id: serverID, projectRoot: p.active.remote.root, files: true) }
            case .action(let key):
                switch key {
                case "files", "changes", "ports":
                    desk.section = WorkspaceSidebarTab(rawValue: key) ?? .files
                    desk.maximized = false
                    desk.sidebar = true
                case "focus": desk.toggleInspector()
                case "terminal": desk.terminal()
                case "monitor":
                    desk.terminal()
                    session.toggleMonitor()
                case "notes": desk.feedback.visible = true
                case "checkpoint": Task { await desk.current?.active.checkpoint() }
                default: break
                }
            case .conversation, .tool: break
            }
        }
    }
}

struct FileSearch: Codable, Equatable, Sendable {
    var query = ""
    var ignored = false
    var sensitive = false

    struct Response: Decodable, Sendable {
        struct Hit: Decodable, Sendable {
            let path: String
            var text: String?
            var line: Int?
        }
        var items = [Hit]()
        var limited = false
    }

    static func location(_ input: String) -> (String, Int?) {
        guard let i = input.lastIndex(of: ":"), let line = Int(input[input.index(after: i)...]), line > 0 else {
            return (input, nil)
        }
        return (String(input[..<i]), line)
    }

    static func matches(_ query: String, _ text: String) -> Bool {
        var chars = text.lowercased()[...]
        for char in query.lowercased() where !char.isWhitespace {
            guard let i = chars.firstIndex(of: char) else { return false }
            chars = chars[chars.index(after: i)...]
        }
        return true
    }
}
