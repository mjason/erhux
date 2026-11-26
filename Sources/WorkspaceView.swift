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

    private enum Sheet: Identifiable {
        case servers(edit: SavedServer?), sessions, operation(RemoteOperation)
        var id: String {
            switch self {
            case .servers: "servers"
            case .sessions: "sessions"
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
            windowBackground.ignoresSafeArea()
            VStack(spacing: 0) {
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if os(iOS)
                if session.state == .attached { terminalKeys }
                #endif
                status
            }
        }
        .navigationTitle(session.name == "main" ? server.displayName : "\(server.displayName) · \(session.name)")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { serverMenu }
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

    @ViewBuilder
    private var windowBackground: some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            Color.clear
                .glassEffect(.regular, in: Rectangle())
                .overlay(WorkspaceTheme.terminal.opacity(0.34))
        } else {
            WorkspaceTheme.terminal
        }
        #else
        WorkspaceTheme.terminal
        #endif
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
            Label(session.state.label, systemImage: session.state == .attached ? "link" : "link.badge.plus")
                .foregroundStyle(session.state == .attached ? WorkspaceTheme.online : WorkspaceTheme.secondary)
            if !session.renderer.isEmpty {
                Divider().frame(height: 10)
                Label(session.renderer, systemImage: "cpu")
                    .foregroundStyle(WorkspaceTheme.secondary)
            }
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .glassPanel(in: Capsule())
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    #if os(iOS)
    private var terminalKeys: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                Button {
                    if session.terminal.isFirstResponder { _ = session.terminal.resignFirstResponder() }
                    else { _ = session.terminal.becomeFirstResponder() }
                } label: {
                    Image(systemName: "keyboard")
                        .frame(minWidth: 42, minHeight: 44)
                }
                .accessibilityLabel("显示或隐藏键盘")
                terminalKey("SPC", accessibility: "SPC 菜单，Control D") { session.sendKey([4]) }
                terminalKey("Esc", accessibility: "Escape") { session.sendKey([27]) }
                terminalKey("Tab", accessibility: "Tab") { session.sendKey([9]) }
                terminalKey("^C", accessibility: "Control C") { session.sendKey([3]) }
                terminalKey("←", accessibility: "左方向键", action: session.terminal.sendKeyLeft)
                terminalKey("↑", accessibility: "上方向键", action: session.terminal.sendKeyUp)
                terminalKey("↓", accessibility: "下方向键", action: session.terminal.sendKeyDown)
                terminalKey("→", accessibility: "右方向键", action: session.terminal.sendKeyRight)
            }
            .padding(.horizontal, 6)
        }
        .scrollIndicators(.hidden)
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium, design: .monospaced))
        .glassPanel(in: Capsule())
        .padding(.horizontal, 10)
    }

    private func terminalKey(_ label: String, accessibility: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).frame(minWidth: 38, minHeight: 44)
        }
        .accessibilityLabel(accessibility)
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

private extension View {
    @ViewBuilder
    func glassPanel(in shape: some Shape) -> some View {
        if #available(macOS 26, iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}
