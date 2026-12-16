import SwiftUI

struct WorkspaceView: View {
    @Environment(ServerCatalog.self) private var catalog
    @Binding var destination: TerminalDestination?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var voice = VoiceInput()
    @State private var tryVoiceOnDismiss = false
    #if os(macOS)
    @State private var voiceShortcut = VoiceShortcut.current
    #endif
    @State private var session: TerminalSession
    @State private var serverID: UUID?
    @State private var sheet: Sheet?
    @State private var didStart = false
    @State private var discovery: ErhuConnection?
    @State private var discoveryID = UUID()
    @State private var sessionList: SessionList?
    @State private var sessionError: String?
    @State private var review: ReviewStore?
    @State private var reviewing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @SceneStorage("erhu.terminal.window") private var savedWindow: Data?
    @State private var showRecoveryProgress = false
    @State private var restoreKeyboard = false
    #endif
    @State private var confirmsTakeover = false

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

    #if os(macOS)
    private var terminalTabs: TerminalTabContext? {
        guard !reviewing, !voice.panelVisible, sheet == nil, session.selectingTabID == nil, let snapshot = session.keyboardTabStatus else { return nil }
        return TerminalTabContext(session: session, snapshot: snapshot)
    }
    #endif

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
        .onChange(of: scenePhase, initial: true) { _, phase in
            session.sceneActive(phase == .active)
        }
        .onChange(of: session.windowState(serverID: serverID)) { _, window in
            if let window { savedWindow = try? JSONEncoder().encode(window) }
        }
        .task(id: scenePhase == .active && session.recovering) {
            showRecoveryProgress = false
            guard scenePhase == .active, session.recovering else { return }
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            showRecoveryProgress = true
        }
        .onChange(of: session.clientName) { _, client in
            if !client.isEmpty, review?.remote.profile == session.profile {
                review?.remote.client = client
            }
        }
        #endif
    }

    private var workspaceTitle: String {
        let name = session.nativeStatus?.session ?? session.name
        return name.isEmpty || name == "main" ? server.displayName : "\(server.displayName) · \(name)"
    }

    private func openReview(_ path: String? = nil) {
        guard !reviewing, !voice.busy, !voice.panelVisible, session.state == .attached, let remote = session.reviewRemote else { return }
        if review?.remote.profile != remote.profile
            || (review?.hasDrafts != true && review?.editing != true && review?.initialDirectory != remote.root)
            || review?.remote.token != remote.token {
            review = ReviewStore(remote: remote)
        } else {
            // Reconnects assign a new terminal ID. Keep the original project and any unsaved draft.
            review?.remote.client = remote.client
        }
        #if os(macOS)
        session.terminal.window?.makeFirstResponder(nil)
        #else
        restoreKeyboard = session.terminal.isFirstResponder
        _ = session.terminal.resignFirstResponder()
        #endif
        reviewing = true
        if let review, !review.editing {
            Task { await review.refresh(path: path, reset: true) }
        }
    }

    private func closeReview() {
        reviewing = false
    }

    private func restoreTerminalFocus() {
        guard !reviewing, !voice.panelVisible, session.state == .attached, sheet == nil else { return }
        #if os(macOS)
        session.terminal.window?.makeFirstResponder(session.terminal)
        #else
        if restoreKeyboard { _ = session.terminal.becomeFirstResponder() }
        #endif
    }

    private var terminalStack: some View {
        ZStack {
            WorkspaceTheme.windowBackground.ignoresSafeArea()
            VStack(spacing: 0) {
                #if os(macOS)
                terminalPane
                #else
                terminalPane.frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.state == .attached { terminalKeys }
                #endif
                if session.nativeStatus == nil { status }
            }
            #if os(macOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #endif
            .allowsHitTesting(!reviewing && !voice.panelVisible)
            .accessibilityHidden(reviewing || voice.panelVisible)
            if reviewing, let review {
                ReviewView(store: review, close: closeReview)
                    .allowsHitTesting(!voice.panelVisible)
                    .accessibilityHidden(voice.panelVisible)
                    .zIndex(1)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 7)))
                    .onDisappear {
                        // Restore focus after the editor/search field releases its responder.
                        Task { @MainActor in restoreTerminalFocus() }
                    }
            }
        }
        .overlay { VoiceLayer(voice: voice, session: session) }
        .onChange(of: voice.panelVisible) { _, visible in
            if visible {
                #if os(macOS)
                if session.terminal.window?.firstResponder === session.terminal {
                    session.terminal.window?.makeFirstResponder(nil)
                }
                #else
                restoreKeyboard = session.terminal.isFirstResponder
                _ = session.terminal.resignFirstResponder()
                #endif
            } else {
                Task { @MainActor in restoreTerminalFocus() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { voice.interrupt() }
        }
        .onChange(of: session.voiceTarget) { _, _ in voice.interrupt() }
        .onChange(of: sheet?.id) { _, id in if id != nil { voice.interrupt() } }
        #if os(macOS)
        .background(VoiceKeyMonitor(handle: handleVoiceKey))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { event in
            if let window = event.object as? NSWindow, window === session.terminal.window { voice.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if let window = event.object as? NSWindow, window === session.terminal.window { voiceShortcut = .current }
        }
        #endif
        .sheet(isPresented: $voice.showSettings, onDismiss: {
            #if os(macOS)
            voiceShortcut = .current
            #endif
            if tryVoiceOnDismiss { tryVoiceOnDismiss = false; voice.tryVoice() }
        }) {
            VoiceSettings(tryVoice: voice.phase == .idle ? { tryVoiceOnDismiss = true } : nil)
        }
        .alert("语音输入", isPresented: Binding(
            get: { voice.alert != nil },
            set: { if !$0 { voice.alert = nil } }
        )) {
            Button("语音输入设置") { voice.showSettings = true }
            Button("好", role: .cancel) {}
        } message: {
            Text(voice.alert ?? "")
        }
    }

    private var terminalToolbar: some View {
        Group { terminalStack }
        .animation(.easeInOut(duration: reduceMotion ? 0.1 : 0.2), value: reviewing)
        .onChange(of: session.reviewPath) { _, path in
            if let path { session.reviewPath = nil; openReview(path) }
        }
        .navigationTitle(reviewing ? "" : workspaceTitle)
        .toolbar {
            if voice.phase == .minimized && (reviewing || session.keyboardTabStatus == nil) {
                ToolbarItem(placement: .primaryAction) {
                    VoiceRestoreButton(voice: voice, compact: true)
                }
            }
            if !reviewing, session.state == .attached, let path = session.nativeStatus?.activeDirectory {
                let title = ToolbarItem(placement: .principal) {
                    DirectoryTitle(workspace: workspaceTitle, path: path)
                }
                #if os(macOS)
                if #available(macOS 26, *) {
                    title.sharedBackgroundVisibility(.hidden)
                } else {
                    title
                }
                #else
                title
                #endif
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if !reviewing, session.state == .attached {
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
                if !reviewing { serverMenu }
            }
            if !reviewing, session.state == .attached {
                ReviewSwitchItem(reviewing: false) { openReview() }
            }
        }
    }

    private var terminalContent: some View {
        Group { terminalToolbar }
        .alert("接管失败", isPresented: Binding(
            get: { session.takeoverError != nil },
            set: { if !$0 { session.takeoverError = nil } }
        )) {
            Button("好", role: .cancel) { session.takeoverError = nil }
        } message: {
            Text(session.takeoverError ?? "")
        }
        .alert("无法切换标签", isPresented: Binding(
            get: { session.tabSelectionError != nil },
            set: { if !$0 { session.tabSelectionError = nil } }
        )) {
            Button("好", role: .cancel) { session.tabSelectionError = nil }
        } message: {
            Text(session.tabSelectionError ?? "")
        }
        #if os(macOS)
        .focusedSceneValue(\.terminalTabs, terminalTabs)
        #endif
        .alert("无法粘贴附件", isPresented: Binding(
            get: { session.attachmentPasteError != nil },
            set: { if !$0 { session.attachmentPasteError = nil } }
        )) {
            if session.canRetryPaste {
                Button("重试") { session.retryPaste() }
            }
            Button("关闭", role: .cancel) { session.cancelAttachmentPaste() }
        } message: {
            Text(session.attachmentPasteError ?? "")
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
            // The unit-test host must not query a saved server or its keychain credentials.
            guard !didStart, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            didStart = true
            switch destination?.launchAction {
            case .chooseServer:
                sheet = .servers(edit: nil)
            case .addServer:
                sheet = .servers(edit: SavedServer(profile: ServerProfile(host: "")))
            case nil:
                #if os(iOS)
                if let savedWindow {
                    guard let window = try? JSONDecoder().decode(TerminalResume.Window.self, from: savedWindow),
                          let saved = catalog.server(window.serverID) else { return }
                    serverID = saved.id
                    session.restoreWindow(window, profile: saved.profile)
                    return
                }
                #endif
                serverID = server.id
                if (try? server.profile.token()) != nil { connect(to: server) }
            }
        }
        .onDisappear {
            voice.interrupt()
            cancelDiscovery()
            #if os(macOS)
            session.close()
            #endif
        }
    }

    private var terminalPane: some View {
        ZStack {
            TerminalSurface(terminal: session.terminal)
                .id(session.id)
                .overlay(alignment: .topLeading) {
                    if let snapshot = session.nativeStatus, snapshot.barRow != nil {
                        GeometryReader { geometry in
                            if let row = session.nativeStatusRow(in: geometry.size) {
                                NativeTerminalStatusBar(snapshot: snapshot, session: session, voice: voice)
                                    #if os(iOS)
                                    .frame(width: geometry.size.width, height: 44)
                                    #else
                                    .frame(width: row.width, height: row.height)
                                    #endif
                                    .offset(y: row.minY)
                            }
                        }
                    }
                }
                #if os(iOS)
                // The server already reserves one terminal row. Extend it for touch controls.
                .padding(.bottom, session.nativeStatus?.barRow == nil ? 0 : 24)
                #endif
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .opacity(session.state == .idle ? 0 : 1)
                .allowsHitTesting(session.state == .attached)
                .accessibilityHidden(session.state == .idle)
            if session.state.canConnect {
                connectCard
            } else if session.state == .connecting {
                ProgressView(session.statusLabel + "…")
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .glassPanel(in: Capsule())
                    #if os(iOS)
                    .opacity(session.recovering && !showRecoveryProgress ? 0 : 1)
                    #endif
            }
        }
    }

    #if os(macOS)
    private func handleVoiceKey(_ event: NSEvent) -> Bool {
        if let key = voice.heldKey {
            if key.released(event) {
                voice.heldKey = nil
                voice.release()
                return event.type == .keyUp
            }
            if event.type == .keyDown, event.keyCode == 53 { voice.cancelHold(); return true }
            return event.type == .keyDown && event.keyCode == key.code
        }
        guard event.type == .keyDown, !reviewing || voice.panelVisible, sheet == nil, !voice.showSettings,
              voice.panelVisible || session.terminal.window?.firstResponder === session.terminal else { return false }
        guard voiceShortcut.matches(event) else { return false }
        if !event.isARepeat && !voice.busy {
            voice.heldKey = voiceShortcut
            voice.press(target: session.voiceTarget)
        }
        return true
    }
    #endif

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
                    Button("复制客户端名称", systemImage: "doc.on.doc") {
                        TerminalSession.copyText(session.clientName)
                    }
                }
                if session.state == .attached {
                    Button("分离会话", systemImage: "rectangle.portrait.and.arrow.right") { session.disconnect() }
                }
            }
            Button("语音输入设置…", systemImage: "mic") { voice.showSettings = true }
                .disabled(voice.busy)
            #if os(iOS)
            if let privacyURL = URL(string: "https://github.com/mjason/erhux/blob/main/PRIVACY.md") {
                Link(destination: privacyURL) {
                    Label("隐私政策", systemImage: "hand.raised")
                }
            }
            #endif
        } label: {
            Label("服务器", systemImage: "server.rack")
                #if os(iOS)
                .labelStyle(.iconOnly)
                #else
                .labelStyle(.titleAndIcon)
                #endif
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
            Label(session.statusLabel, systemImage: session.state == .attached ? "link" : "link.badge.plus")
                .foregroundStyle(session.state == .attached ? WorkspaceTheme.online : WorkspaceTheme.secondary)
            if session.isUploadingAttachment {
                Divider().frame(height: 10)
                Label("正在上传附件", systemImage: "arrow.up.circle")
                    .foregroundStyle(WorkspaceTheme.secondary)
            }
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
        #if os(macOS)
        .padding(.top, 8)
        .padding(.bottom, 4)
        #else
        .padding(.vertical, 6)
        #endif
    }

    #if os(iOS)
    private var terminalKeys: some View {
        TerminalKeyBar(session: session, voice: voice)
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

    private func cancelDiscovery() {
        discoveryID = UUID()
        discovery?.disconnect()
        discovery = nil
    }
}

private struct DirectoryTitle: View {
    let workspace: String
    let path: String
    @State private var showingPath = false

    #if os(macOS)
    private var directoryLabel: Text {
        guard let name = path.split(separator: "/").last else {
            return Text(verbatim: path)
        }
        let parent = Text(verbatim: String(path[..<name.startIndex])).foregroundStyle(WorkspaceTheme.secondary)
        let current = Text(verbatim: String(path[name.startIndex...])).fontWeight(.medium)
        return Text("\(parent)\(current)")
    }
    #endif

    var body: some View {
        Button {
            showingPath = true
        } label: {
            #if os(macOS)
            HStack(spacing: 5) {
                Image(systemName: "folder")
                    .foregroundStyle(WorkspaceTheme.secondary)
                directoryLabel
                    .truncationMode(.middle)
            }
            .font(.callout.weight(.regular))
            .padding(.horizontal, 6)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
            .frame(maxWidth: 420)
            #else
            VStack(spacing: 1) {
                Text(verbatim: workspace)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: (path as NSString).lastPathComponent)
                    .font(.subheadline.weight(.semibold))
                    .truncationMode(.middle)
            }
            #endif
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .help(path)
        .accessibilityLabel("当前目录，\(path)")
        .popover(isPresented: $showingPath) {
            DirectoryDetails(path: path)
                .padding(14)
                .frame(idealWidth: 300, maxWidth: 340, alignment: .leading)
                .presentationCompactAdaptation(.popover)
        }
    }
}

struct DirectoryDetails: View {
    let path: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .vertical) {
                pathText
                ScrollView { pathText }
            }
            .frame(maxHeight: 160, alignment: .topLeading)
            Button("复制完整路径", systemImage: "doc.on.doc") {
                TerminalSession.copyText(path)
                dismiss()
            }
            .buttonStyle(.bordered)
        }
    }

    private var pathText: some View {
        Text(verbatim: path)
            .font(.callout.monospaced())
            .lineLimit(nil)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}
