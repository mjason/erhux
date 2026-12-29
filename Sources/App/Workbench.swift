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
    static let sections: [[Self]] = [
        [.open, .recent, .grep, .actions],
        [.tasks, .git, .runs, .drafts],
        [.history, .commands, .handoff],
    ]

    var shortName: String {
        switch self {
        case .handoff: String(localized: "Handoff")
        case .tasks: String(localized: "Tasks")
        default: name
        }
    }

    var shortcut: KeyboardShortcut? {
        switch self {
        case .open: KeyboardShortcut("p")
        case .recent: KeyboardShortcut("e")
        case .grep: KeyboardShortcut("f", modifiers: [.command, .shift])
        case .actions: KeyboardShortcut("p", modifiers: [.command, .shift])
        default: nil
        }
    }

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
            ForEach(WorkbenchPage.sections[0]) { item($0).keyboardShortcut($0.shortcut) }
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

    // Keep unsent input scoped to this presentation, including when switching tools.
    @State private var followUp = ""
    @State private var commitMessage = ""
    @State private var experiment = Experiment.Draft()
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 760 && !typeSize.isAccessibilitySize
            HStack(spacing: 0) {
                if wide {
                    sidebar
                    Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
                }
                VStack(spacing: 0) {
                    header(wide: wide)
                    if !wide { compactNavigation }
                    if let note = tools.error {
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(verbatim: note).font(.callout).lineLimit(3).help(note)
                            Spacer(minLength: 0)
                            Button("Dismiss", systemImage: "xmark") { tools.error = nil }
                                .labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle())
                        }.foregroundStyle(.orange).padding(.horizontal, 16).padding(.vertical, 5)
                            .background(.orange.opacity(0.08))
                    }
                    pageContent.id(tools.page)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(macOS)
            .frame(width: 868, height: 574)
            .background(WorkspaceTheme.terminal.opacity(0.72))
        #else
            .presentationDetents([.large])
            .presentationBackground(.thinMaterial)
            .background(WorkspaceTheme.terminal.opacity(0.8).ignoresSafeArea())
        #endif
        .preferredColorScheme(.dark)
        .tint(WorkspaceTheme.accent)
        .buttonBorderShape(.capsule)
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

    @ViewBuilder private var pageContent: some View {
        switch tools.page {
        case .tasks: TaskCenter(panel: self)
        case .drafts: DraftQueuePanel(panel: self, draft: $followUp)
        case .history: AgentHistoryPanel(panel: self)
        case .git: RepositoryPanel(panel: self, message: $commitMessage)
        case .runs: ParallelPanel(panel: self, draft: $experiment)
        case .commands: CommandHistoryPanel(panel: self)
        case .handoff: HandoffPanel(panel: self)
        case .open, .recent, .actions, .grep:
            WorkspacePalette(panel: self, page: tools.page)
        }
    }

    private func header(wide: Bool) -> some View {
        HStack(spacing: 10) {
            if wide {
                Text(tools.page.name).font(.title3.bold())
            } else {
                Menu {
                    ForEach(WorkbenchPage.sections, id: \.self) { pages in
                        Section {
                            ForEach(pages) { page in
                                Button(page.name, systemImage: page.icon) { tools.show(page) }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(tools.page.name).font(.headline).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).menuIndicator(.hidden).layoutPriority(1)
            }
            Spacer(minLength: 0)
            if !wide, let project = desk.current {
                Text(verbatim: project.sourceName).foregroundStyle(.secondary)
                    .font(.subheadline).lineLimit(1).truncationMode(.middle)
            }
            Button("Done", systemImage: "xmark") { tools.presented = false }
                .keyboardShortcut(.cancelAction).labelStyle(.iconOnly)
                .buttonStyle(WorkbenchIconStyle()).help("Done")
        }.padding(.leading, 18).padding(.trailing, 14).frame(minHeight: 54)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").foregroundStyle(WorkspaceTheme.accent)
                    .frame(width: 22)
                Text(verbatim: desk.current?.sourceName ?? session.name)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(desk.current?.active.remote.root ?? session.name)
            }.frame(minHeight: 54).padding(.horizontal, 19)
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(WorkbenchPage.sections, id: \.self) { pages in
                        if pages.first != .open { Divider().padding(.horizontal, 9).padding(.vertical, 9) }
                        ForEach(pages) { page in navigationItem(page, wide: true) }
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }
        }.frame(width: 202).background(.white.opacity(0.04))
    }

    private var compactNavigation: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 3) {
                    ForEach(WorkbenchPage.sections.flatMap { $0 }) { page in
                        navigationItem(page, wide: false).id(page)
                    }
                }.padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 13)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 13)
                }
            }
            .onChange(of: tools.page, initial: true) { _, page in
                proxy.scrollTo(page, anchor: .center)
            }
        }.padding(.bottom, 10)
    }

    private func navigationItem(_ page: WorkbenchPage, wide: Bool) -> some View {
        let current = tools.page == page
        let count = page == .tasks ? TaskInbox.shared.count : page == .drafts ? session.followUps.items.count : 0
        return Button {
            if !current { tools.show(page) }
        } label: {
            HStack(spacing: wide ? 9 : 6) {
                Image(systemName: page.icon).frame(width: wide ? 22 : 18)
                    .foregroundStyle(current ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                Text(page.shortName).lineLimit(1)
                if wide { Spacer(minLength: 0) }
                if count > 0 {
                    Text(count, format: .number).font(.caption.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.white.opacity(0.09), in: Capsule())
                } else if wide, let shortcut = page.shortcut {
                    Text(
                        verbatim: (shortcut.modifiers.contains(.shift) ? "⇧⌘" : "⌘")
                            + String(shortcut.key.character).uppercased()
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(wide ? .body : .subheadline).fontWeight(current ? .semibold : .regular)
            .foregroundStyle(current ? WorkspaceTheme.accent : WorkspaceTheme.text)
            .padding(.horizontal, wide ? 9 : 10)
            #if os(macOS)
                .frame(minHeight: 34)
            #else
                .frame(minHeight: 44)
            #endif
            .background(WorkspaceTheme.accent.opacity(current ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(WorkbenchRowStyle()).keyboardShortcut(page.shortcut).help(page.name)
        .accessibilityIdentifier("workbench.page." + page.id)
        .accessibilityAddTraits(current ? .isSelected : [])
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

struct WorkbenchRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(label: configuration.label, pressed: configuration.isPressed)
    }
    private struct Row: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            label.contentShape(Rectangle())
                .background(
                    .white.opacity(pressed ? 0.12 : hover && enabled ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 9)
                )
                .opacity(enabled ? 1 : 0.45)
                .onHover { hover = $0 }
        }
    }
}

struct WorkbenchIconStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            #if os(macOS)
                .frame(minWidth: 30, minHeight: 30)
            #else
                .frame(minWidth: 44, minHeight: 44)
            #endif
            .foregroundStyle(configuration.role == .destructive ? Color.red : WorkspaceTheme.accent)
            .background(.white.opacity(configuration.isPressed ? 0.14 : 0.055), in: Circle())
            .contentShape(Circle()).opacity(enabled ? 1 : 0.38)
    }
}

extension View {
    // Keep inline actions legible on scrollable surfaces and reserve glass for
    // the primary action. Applying glass to the entire list also affects its menus.
    func workbenchActions() -> some View {
        self.buttonStyle(.bordered).buttonBorderShape(.capsule)
    }

    func workbenchPrimary() -> some View {
        self.workspaceButtonStyle(prominent: true).tint(.blue)
    }

    func workbenchField(focused: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return self.textFieldStyle(.plain).padding(.horizontal, 12).padding(.vertical, 6)
            #if os(macOS)
                .frame(minHeight: 38)
            #else
                .frame(minHeight: 44)
            #endif
            .background(.black.opacity(0.22), in: shape)
            .overlay {
                shape.strokeBorder(focused ? WorkspaceTheme.accent.opacity(0.6) : .white.opacity(0.12))
                    .allowsHitTesting(false)
            }
    }
}

struct WorkbenchFilter: View {
    let prompt: LocalizedStringKey
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).focused($focused).autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") {
                    text = ""
                    focused = true
                }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }.workbenchField(focused: focused)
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

    static func folder(_ path: String, project: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return [project, folder].filter { !$0.isEmpty }.joined(separator: "  /  ")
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
