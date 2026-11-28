import SwiftUI

struct WorkspaceView: View {
    @Environment(ServerCatalog.self) private var catalog
    @Binding var destination: TerminalDestination?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var session: TerminalSession
    @State private var serverID: UUID?
    @State private var sheet: Sheet?
    @State private var didStart = false
    @State private var discovery: ErhuConnection?
    @State private var discoveryID = UUID()
    @State private var sessionList: SessionList?
    @State private var sessionError: String?
    @State private var confirmsTakeover = false

    private enum Sheet: Identifiable {
        case servers(edit: SavedServer?), sessions, codex(SavedServer), operation(RemoteOperation)
        var id: String {
            switch self {
            case .servers: "servers"
            case .sessions: "sessions"
            case .codex(let server): "codex-\(server.id)"
            case .operation(let operation): operation.id.uuidString
            }
        }
    }

    init(destination: Binding<TerminalDestination?> = .constant(nil)) {
        _destination = destination
        _serverID = State(initialValue: destination.wrappedValue?.serverID)
        _session = State(initialValue: TerminalSession(name: destination.wrappedValue?.session ?? "main"))
    }

    private var server: SavedServer { catalog.server(serverID) ?? catalog.preferred }

    var body: some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            terminalContent
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .containerBackground(.clear, for: .window)
        } else {
            terminalContent
        }
        #else
        NavigationStack {
            terminalContent
                .navigationBarTitleDisplayMode(.inline)
        }
        #endif
    }

    private var terminalContent: some View {
        ZStack {
            WorkspaceTheme.windowBackground.ignoresSafeArea()
            VStack(spacing: 0) {
                #if os(macOS)
                terminalPane
                #else
                terminalPane.frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.state == .attached { terminalKeys }
                #endif
                status
            }
            #if os(macOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #endif
        }
        .navigationTitle(session.name == "main" ? server.displayName : "\(server.displayName) · \(session.name)")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if session.state == .attached {
                    Button {
                        confirmsTakeover = true
                    } label: {
                        if session.takingOver {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    .disabled(session.takingOver)
                    .accessibilityLabel(session.takingOver ? "接管中" : "接管")
                    .accessibilityHint("分离同一会话的其他远程客户端，并按当前屏幕重绘")
                    .help("接管当前会话并分离其他客户端")
                    .confirmationDialog("接管当前会话？", isPresented: $confirmsTakeover, titleVisibility: .visible) {
                        Button("接管并分离其他客户端", role: .destructive, action: session.takeOverDisplay)
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("同一会话中的其他远程客户端将断开，正在运行的程序会继续运行。")
                    }
                }
                serverMenu
            }
        }
        .alert("接管失败", isPresented: Binding(
            get: { session.takeoverError != nil },
            set: { if !$0 { session.takeoverError = nil } }
        )) {
            Button("好", role: .cancel) { session.takeoverError = nil }
        } message: {
            Text(session.takeoverError ?? "")
        }
        .foregroundStyle(WorkspaceTheme.text)
        .preferredColorScheme(.dark)
        .sheet(item: $sheet, onDismiss: {
            cancelDiscovery()
            presentOperation()
        }) { sheet in
            switch sheet {
            case .servers(let edit):
                ServerPicker(selectedID: serverID, edit: edit, openServer: chooseFromPicker)
                    #if os(macOS)
                    .frame(width: 480, height: 385)
                    #endif
            case .sessions:
                sessionPicker
                    #if os(macOS)
                    .frame(width: 420, height: 320)
                    #endif
            case .codex(let server):
                CodexWorkspaceView(server: server)
            case .operation(let operation):
                OperationSheet(operation: operation, serverName: server.displayName)
                    #if os(macOS)
                    .frame(minWidth: 440, minHeight: 240)
                    #endif
            }
        }
        .onChange(of: session.operations.first?.id) { presentOperation() }
        .task {
            guard !didStart else { return }
            didStart = true
            switch destination?.launchAction {
            case .chooseServer:
                sheet = .servers(edit: nil)
            case .addServer:
                sheet = .servers(edit: SavedServer(profile: ServerProfile(host: "")))
            case nil:
                serverID = server.id
                if (try? server.profile.token()) != nil { connect(to: server) }
            }
        }
        .onDisappear {
            cancelDiscovery()
            session.close()
        }
    }

    private var terminalPane: some View {
        ZStack {
            TerminalSurface(terminal: session.terminal)
                .id(session.id)
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .opacity(session.state == .idle ? 0 : 1)
                .allowsHitTesting(session.state == .attached)
                .accessibilityHidden(session.state == .idle)
            if session.state.canConnect {
                connectCard
            } else if session.state == .connecting {
                ProgressView("正在连接…")
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .glassPanel(in: Capsule())
            }
        }
    }

    private var serverMenu: some View {
        Menu {
            Section("服务器") {
                ForEach(catalog.servers) { candidate in
                    Button {
                        openFromMenu(candidate)
                    } label: {
                        Label(candidate.displayName,
                              systemImage: candidate.id == serverID ? "checkmark" : "server.rack")
                    }
                }
                Button("管理服务器…", systemImage: "slider.horizontal.3") {
                    sheet = .servers(edit: nil)
                }
            }
            Section("会话") {
                Button("会话列表…", systemImage: "list.bullet.rectangle") { refreshSessions() }
                if !session.clientName.isEmpty {
                    Button("复制客户端名称", systemImage: "doc.on.doc") { copyClientName() }
                }
                if session.state == .attached {
                    Button("分离会话", systemImage: "rectangle.portrait.and.arrow.right") { session.disconnect() }
                }
            }
        } label: {
            Label("服务器", systemImage: "server.rack")
                .labelStyle(.titleAndIcon)
        }
        .help("服务器与会话")
        .accessibilityIdentifier("server-menu")
    }

    private var connectCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 27, weight: .light))
                .foregroundStyle(WorkspaceTheme.accent)
                .accessibilityHidden(true)
            Text(server.profile.endpoint)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(WorkspaceTheme.secondary)
            if case .failed(let message) = session.state {
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 320)
            }
            connectButton
        }
        .padding(24)
        .glassPanel(in: RoundedRectangle(cornerRadius: 24))
        .padding(20)
    }

    private var connectAction: some View {
        Button {
            connect(to: server)
        } label: {
            Label(session.state == .idle ? "连接 Erhu" : "重新连接", systemImage: "bolt.fill")
        }
    }

    @ViewBuilder
    private var connectButton: some View {
        if #available(macOS 26, iOS 26, *) {
            connectAction.buttonStyle(.glassProminent).tint(WorkspaceTheme.accent)
        } else {
            connectAction.buttonStyle(.borderedProminent).tint(WorkspaceTheme.accent)
        }
    }

    private var status: some View {
        HStack(spacing: 11) {
            Label(session.takeoverNotice ?? session.state.label, systemImage: session.state == .attached ? "link" : "link.badge.plus")
                .foregroundStyle(session.state == .attached ? WorkspaceTheme.online : WorkspaceTheme.secondary)
            if !session.renderer.isEmpty {
                Divider().frame(height: 10)
                Label(session.renderer, systemImage: "cpu")
                    .foregroundStyle(WorkspaceTheme.secondary)
            }
            Divider().frame(height: 10)
            Button {
                sheet = .codex(server)
            } label: {
                Label("Codex", systemImage: "bubble.left.and.bubble.right")
                    .foregroundStyle(WorkspaceTheme.accent)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("open-codex")
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .glassPanel(in: Capsule())
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 12)
        #if os(macOS)
        .padding(.top, 8)
        .padding(.bottom, 4)
        #else
        .padding(.vertical, 6)
        #endif
    }

    #if os(iOS)
    private var terminalKeys: some View {
        TerminalKeyBar(session: session)
    }
    #endif

    private var sessionPicker: some View {
        NavigationStack {
            Group {
                if let error = sessionError {
                    ContentUnavailableView("无法查询会话", systemImage: "exclamationmark.circle", description: Text(error))
                } else if let list = sessionList {
                    if list.sessions.isEmpty {
                        ContentUnavailableView("没有运行中的会话", systemImage: "terminal")
                    } else {
                        List(list.sessions, id: \.self) { name in
                            Button {
                                sheet = nil
                                openFromMenu(server, session: name)
                            } label: {
                                HStack {
                                    Label(name, systemImage: "terminal")
                                    Spacer()
                                    if name == list.defaultSession { Text("默认").foregroundStyle(.secondary) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    ProgressView("正在查询会话…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("会话")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { sheet = nil } }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新", systemImage: "arrow.clockwise") { refreshSessions() }
                        .disabled(discovery != nil)
                }
            }
        }
    }

    private func chooseFromPicker(_ choice: SavedServer, edited: Bool) {
        sheet = nil
        #if os(macOS)
        if session.state == .attached, choice.id != serverID {
            openFromMenu(choice)
            return
        }
        #endif
        activate(choice, sessionName: choice.id == serverID ? session.name : "main", reconnect: edited)
    }

    private func openFromMenu(_ choice: SavedServer, session name: String = "main") {
        #if os(macOS)
        openWindow(id: "terminal", value: TerminalDestination(serverID: choice.id, session: name))
        #else
        activate(choice, sessionName: name)
        #endif
    }

    private func activate(_ choice: SavedServer, sessionName: String, reconnect: Bool = false) {
        if reconnect || serverID != choice.id || session.name != sessionName ||
            (session.profile != nil && session.profile != choice.profile) {
            session.close()
            session = TerminalSession(name: sessionName)
        }
        serverID = choice.id
        #if os(macOS)
        var updated = destination ?? TerminalDestination()
        updated.serverID = choice.id
        updated.session = sessionName
        updated.launchAction = nil
        destination = updated
        #else
        catalog.remember(choice.id)
        #endif
        if session.state.canConnect { connect(to: choice) }
    }

    private func connect(to choice: SavedServer) {
        do {
            guard let token = try choice.profile.token() else {
                sheet = .servers(edit: choice)
                return
            }
            session.connect(profile: choice.profile, token: token)
        } catch {
            session.state = .failed(error.localizedDescription)
        }
    }

    private func refreshSessions() {
        cancelDiscovery()
        sessionList = nil
        sessionError = nil
        let requestID = discoveryID
        do {
            guard let token = try server.profile.token() else {
                sheet = .servers(edit: server)
                return
            }
            sheet = .sessions
            let request = ErhuConnection(profile: server.profile, token: token, request: .sessions) { event in
                DispatchQueue.main.async {
                    guard discoveryID == requestID else { return }
                    discovery = nil
                    switch event {
                    case .sessions(let list): sessionList = list
                    case .failed(let error): sessionError = error.localizedDescription
                    default: sessionError = ErhuError.disconnected.localizedDescription
                    }
                }
            }
            discovery = request
            request.start()
        } catch {
            sheet = .sessions
            sessionError = error.localizedDescription
        }
    }

    private func presentOperation() {
        guard sheet == nil, let operation = session.dequeueOperation() else { return }
        sheet = .operation(operation)
    }

    private func copyClientName() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(session.clientName, forType: .string)
        #else
        UIPasteboard.general.string = session.clientName
        #endif
    }

    private func cancelDiscovery() {
        discoveryID = UUID()
        discovery?.disconnect()
        discovery = nil
    }
}

#if os(iOS)
private struct TerminalKeyBar: View {
    let session: TerminalSession
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 17

    private struct Key: Identifiable {
        let id: String
        let accessibility: String
        let systemImage: String?
        let action: () -> Void

        init(_ label: String, _ accessibility: String, systemImage: String? = nil, action: @escaping () -> Void) {
            id = label
            self.accessibility = accessibility
            self.systemImage = systemImage
            self.action = action
        }
    }

    private var commands: [Key] {
        [
            Key("键盘", "显示或隐藏键盘", systemImage: "keyboard") {
                if session.terminal.isFirstResponder { _ = session.terminal.resignFirstResponder() }
                else { _ = session.terminal.becomeFirstResponder() }
            },
            Key("SPC", "SPC 菜单，Control D") { session.sendKey([4]) },
            Key("Esc", "Escape") { session.sendKey([27]) },
            Key("Tab", "Tab") { session.sendKey([9]) },
            Key("^C", "Control C") { session.sendKey([3]) }
        ]
    }

    private var arrows: [Key] {
        [
            Key("←", "左方向键", systemImage: "arrow.left", action: session.terminal.sendKeyLeft),
            Key("↑", "上方向键", systemImage: "arrow.up", action: session.terminal.sendKeyUp),
            Key("↓", "下方向键", systemImage: "arrow.down", action: session.terminal.sendKeyDown),
            Key("→", "右方向键", systemImage: "arrow.right", action: session.terminal.sendKeyRight)
        ]
    }

    var body: some View {
        let commands = self.commands
        let arrows = self.arrows
        ViewThatFits(in: .horizontal) {
            row(commands + arrows)
            VStack(spacing: 1) {
                row(commands)
                row(arrows)
            }
            VStack(spacing: 1) {
                row(Array(commands.prefix(3)))
                row(Array(commands.dropFirst(3)))
                row(arrows)
            }
            ScrollView(.horizontal) {
                row(commands + arrows)
            }
            .scrollIndicators(.hidden)
        }
        .buttonStyle(.plain)
        .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
        .padding(4)
        .glassPanel(in: RoundedRectangle(cornerRadius: 24))
        .frame(maxWidth: 720)
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain)
    }

    private func row(_ keys: [Key]) -> some View {
        HStack(spacing: 0) {
            ForEach(keys) { key in
                Button(action: key.action) {
                    Group {
                        if let image = key.systemImage {
                            Image(systemName: image)
                        } else {
                            Text(key.id)
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 10)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(key.accessibility)
            }
        }
    }
}
#endif

extension View {
    @ViewBuilder
    func glassPanel(in shape: some Shape) -> some View {
        if #available(macOS 26, iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}
