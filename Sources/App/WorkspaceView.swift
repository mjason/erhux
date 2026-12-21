import SwiftUI

struct WorkspaceView: View {
    @Environment(ServerCatalog.self) private var catalog
    @Binding var destination: TerminalDestination?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var voice = VoiceInput()
    @AppStorage(VoiceLibrary.learnKey) private var learnVoice = false
    @AppStorage(VoiceLibrary.contextKey) private var projectHints = false
    @State private var showVoiceHistory = false
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    @State private var voiceShortcut = VoiceShortcut.current
    #else
    @State private var tryVoiceOnDismiss = false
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
        session.closeSPC()
        session.closeMonitor()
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
        updateProjectWords()
    }

    private func updateProjectWords() {
        voice.projectWords = []
        guard let directory = session.nativeStatus?.activeDirectory, !directory.isEmpty,
              let profile = session.profile else { voice.context = nil; return }
        let server = profile.endpoint
        if voice.context?.directory != directory || voice.context?.server != server {
            voice.context = VoiceContext(server: server, directory: directory)
        }
        let name = (directory as NSString).lastPathComponent
        guard let review, review.remote.profile == session.profile,
              review.initialDirectory == directory || review.project?.root == directory else {
            voice.projectWords = [name]
            return
        }
        if let project = review.project, project.git { voice.context?.project = project.root }
        let files = [(review.file as NSString).lastPathComponent] + review.tabs.map(\.name)
            + review.visible.lazy.filter { !$0.ignored && !$0.dir }.prefix(48).map(\.name)
        let source = review.mode == .source && !review.loading ? review.source : ""
        voice.projectWords = VoiceVocabulary.projectWords(name: name, files: files, source: source)
    }

    private var projectLookup: VoiceContext? {
        guard learnVoice || projectHints, let profile = session.profile,
              let cwd = session.nativeStatus?.activeDirectory, !cwd.isEmpty else { return nil }
        return VoiceContext(server: profile.endpoint, directory: cwd)
    }

    private func resolveVoiceProject() async {
        guard let context = projectLookup, let remote = session.reviewRemote else { return }
        // Resolve just the root, without fetching any source or walking the file tree.
        do {
            try await Task.sleep(for: .milliseconds(350))
            let project = try JSONDecoder().decode(ReviewStore.Project.self, from: await remote.fetch("open"))
            guard !Task.isCancelled, project.git, projectLookup == context,
                  context.contains(project.root) else { return }
            voice.context?.project = project.root
        } catch { /* Directory-scoped learning works without workspace support. */ }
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
                    .overlay(alignment: .bottom) {
                        if voice.busy && !voice.panelVisible {
                            VoiceRecordingBanner(voice: voice).padding(.bottom, 8)
                        }
                    }
                if session.state == .attached { terminalKeys }
                #endif
                if session.state != .attached { status }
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
        .onAppear { voice.prepareMicrophone() }
        .onChange(of: voice.panelVisible) { _, visible in
            if visible {
                session.closeSPC()
                session.closeMonitor()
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
            if phase != .active {
                session.closeSPC()
                if phase == .background || session.monitor?.pinned == false { session.closeMonitor() }
                voice.interrupt()
            }
        }
        .onChange(of: session.voiceTarget) { _, _ in voice.interrupt(); updateProjectWords() }
        .onChange(of: session.nativeStatus?.activeDirectory, initial: true) { _, _ in updateProjectWords() }
        .task(id: projectLookup) { await resolveVoiceProject() }
        .sheet(isPresented: $showVoiceHistory) { VoiceHistoryView(voice: voice, session: session) }
        .onChange(of: sheet?.id) { _, id in if id != nil { session.closeSPC(); session.closeMonitor(); voice.interrupt() } }
        #if os(macOS)
        .background(VoiceKeyMonitor(handle: handleVoiceKey))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { event in
            if let window = event.object as? NSWindow, window === session.terminal.window { session.closeSPC(); voice.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if let window = event.object as? NSWindow, window === session.terminal.window { voiceShortcut = .current }
        }
        .onChange(of: voice.showSettings) { _, show in
            guard show else { return }
            voice.showSettings = false
            openSettings()
        }
        #else
        .sheet(isPresented: $voice.showSettings, onDismiss: {
            if tryVoiceOnDismiss { tryVoiceOnDismiss = false; voice.tryVoice() }
        }) {
            VoiceSettings(tryVoice: voice.phase == .idle ? { tryVoiceOnDismiss = true } : nil)
        }
        #endif
        .alert("Voice Input", isPresented: Binding(
            get: { voice.alert != nil },
            set: { if !$0 { voice.alert = nil } }
        )) {
            Button("Voice Input Settings") { voice.showSettings = true }
            Button("OK", role: .cancel) {}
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
                    .accessibilityLabel(session.takingOver ? String(localized: "Taking Over") : String(localized: "Take Over"))
                    .accessibilityHint("Disconnect other remote clients in this session and redraw for this screen.")
                    .help("Take over this session and detach other clients")
                    .confirmationDialog("Take over this session?", isPresented: $confirmsTakeover, titleVisibility: .visible) {
                        Button("Take Over and Detach Other Clients", role: .destructive, action: session.takeOverDisplay)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Other remote clients will be disconnected from this session. Running programs will keep working.")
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
        .alert("Couldn’t Take Over Session", isPresented: Binding(
            get: { session.takeoverError != nil },
            set: { if !$0 { session.takeoverError = nil } }
        )) {
            Button("OK", role: .cancel) { session.takeoverError = nil }
        } message: {
            Text(session.takeoverError ?? "")
        }
        .alert("SPC Command Unavailable", isPresented: $session.spcFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the active session and pane, then open SPC again.")
        }
        .alert("Couldn’t Switch Tabs", isPresented: Binding(
            get: { session.tabSelectionError != nil },
            set: { if !$0 { session.tabSelectionError = nil } }
        )) {
            Button("OK", role: .cancel) { session.tabSelectionError = nil }
        } message: {
            Text(session.tabSelectionError ?? "")
        }
        #if os(macOS)
        .focusedSceneValue(\.terminalTabs, terminalTabs)
        #endif
        .alert("Couldn’t Paste Attachment", isPresented: Binding(
            get: { session.attachmentPasteError != nil },
            set: { if !$0 { session.attachmentPasteError = nil } }
        )) {
            if session.canRetryPaste {
                Button("Retry") { session.retryPaste() }
            }
            Button("Close", role: .cancel) { session.cancelAttachmentPaste() }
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
                    .frame(width: 500, height: 524)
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
            VStack(spacing: 0) {
                TerminalSurface(terminal: session.terminal)
                    .id(session.id)
                    .frame(maxHeight: .infinity, alignment: .top)
                if session.usesExternalStatus {
                    // Reserve the same space before the first snapshot and across session changes.
                    Color.clear
                        #if os(iOS)
                        .frame(height: 44)
                        #else
                        .frame(height: 28)
                        #endif
                        .overlay {
                            if let snapshot = session.nativeStatus {
                                NativeTerminalStatusBar(snapshot: snapshot, session: session, voice: voice)
                            }
                        }
                        #if os(macOS)
                        .padding(.bottom, 8)
                        #endif
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .opacity(session.state == .idle ? 0 : 1)
            .allowsHitTesting(session.state == .attached)
            .accessibilityHidden(session.state == .idle)
            // macOS snaps the terminal to whole rows. Floating panels must not
            // expand the stack and recenter the terminal in the leftover space.
            .overlay {
                if let menu = session.spcMenu {
                    NativeSPCPanel(menu: menu, highlight: session.highlightSPC, activate: { item in
                        guard session.spcMenu?.page == item.parent else { return }
                        session.handleSPCKey(item.key)
                    }, back: { session.handleSPCKey("\u{7f}") }, dismiss: session.closeSPC)
                        .transition(.opacity)
                } else if #available(macOS 15, iOS 18, *), let monitor = session.monitor {
                    HostMonitorPanel(monitor: monitor, host: session.profile?.host ?? "", dismiss: session.closeMonitor)
                        .transition(.opacity)
                }
            }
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
        guard sheet == nil, !voice.showSettings, !showVoiceHistory else { return false }
        let enabled = voice.panelVisible || (!reviewing && session.terminal.window?.firstResponder === session.terminal)
        return voice.handleKey(event, shortcut: voiceShortcut, enabled: enabled, target: session.voiceTarget)
    }
    #endif

    private var serverMenu: some View {
        Menu {
            Section("Servers") {
                ForEach(catalog.servers) { candidate in
                    Button {
                        openFromMenu(candidate)
                    } label: {
                        Label(candidate.displayName,
                              systemImage: candidate.id == serverID ? "checkmark" : "server.rack")
                    }
                }
                Button("Manage Servers…", systemImage: "slider.horizontal.3") {
                    sheet = .servers(edit: nil)
                }
            }
            Section("Sessions") {
                Button("List Sessions…", systemImage: "list.bullet.rectangle") { refreshSessions() }
                if !session.clientName.isEmpty {
                    Button("Copy Client Name", systemImage: "doc.on.doc") {
                        TerminalSession.copyText(session.clientName)
                    }
                }
                if session.state == .attached {
                    Button("Detach Session", systemImage: "rectangle.portrait.and.arrow.right") { session.disconnect() }
                }
            }
            Section("Local Settings") {
                Button("Dictation History", systemImage: "clock.arrow.circlepath") { showVoiceHistory = true }
                    .disabled(voice.busy)
                #if os(iOS)
                Button("Voice Input…", systemImage: "mic") { voice.showSettings = true }
                    .disabled(voice.busy)
                if let privacyURL = URL(string: "https://github.com/mjason/erhux/blob/main/PRIVACY.md") {
                    Link(destination: privacyURL) {
                        Label("Privacy Policy", systemImage: "hand.raised")
                    }
                }
                #endif
            }
        } label: {
            Label("Servers", systemImage: "server.rack")
                #if os(iOS)
                .labelStyle(.iconOnly)
                #else
                .labelStyle(.titleAndIcon)
                #endif
        }
        .help("Servers and Sessions")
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

    private var connectButton: some View {
        Button {
            connect(to: server)
        } label: {
            Label(session.state == .idle ? String(localized: "Connect to Erhu") : String(localized: "Reconnect"), systemImage: "bolt.fill")
        }
        .workspaceButtonStyle(prominent: true)
        .controlSize(.large)
        .buttonBorderShape(.capsule)
    }

    private var status: some View {
        HStack(spacing: 11) {
            Label(session.statusLabel, systemImage: session.state == .attached ? "link" : "link.badge.plus")
                .foregroundStyle(session.state == .attached ? WorkspaceTheme.online : WorkspaceTheme.secondary)
            if session.isUploadingAttachment {
                Divider().frame(height: 10)
                Label("Uploading Attachment", systemImage: "arrow.up.circle")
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
                    ContentUnavailableView("Couldn’t List Sessions", systemImage: "exclamationmark.circle", description: Text(error))
                } else if let list = sessionList {
                    if list.sessions.isEmpty {
                        ContentUnavailableView("No Active Sessions", systemImage: "terminal")
                    } else {
                        List(list.sessions, id: \.self) { name in
                            Button {
                                sheet = nil
                                openFromMenu(server, session: name)
                            } label: {
                                HStack {
                                    Label(name, systemImage: "terminal")
                                    Spacer()
                                    if name == list.defaultSession { Text("Default").foregroundStyle(.secondary) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(WorkspaceRowStyle())
                        }
                    }
                } else {
                    ProgressView("Loading Sessions…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Sessions")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { sheet = nil } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { refreshSessions() }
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
        .accessibilityLabel("Current directory, \(path)")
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
            Button("Copy Full Path", systemImage: "doc.on.doc") {
                TerminalSession.copyText(path)
                dismiss()
            }
            .workspaceButtonStyle()
            .buttonBorderShape(.capsule)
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
