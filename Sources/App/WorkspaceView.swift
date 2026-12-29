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
    @State private var pendingTask: TaskRoute?
    @State private var pendingRestore: (session: UUID, state: WorkspaceHandoff)?
    @AppStorage("erhu.monitorSaved") private var monitorSaved = false
    private struct SwitchRequest {
        let server: SavedServer
        let name: String
        let reconnect: Bool
    }
    @State private var afterPicker: (() -> Void)?
    @State private var pendingSwitch: SwitchRequest?
    @State private var savingBeforeSwitch = false
    @State private var sheet: Sheet?
    @State private var didStart = false
    @State private var discovery: ErhuConnection?
    @State private var discoveryID = UUID()
    @State private var sessionList: SessionList?
    @State private var sessionError: String?
    @State private var desk = WorkspaceDesk()
    private var focusedTerminal: TerminalSession {
        if desk.splitTerminal.focusedSecond, let second = desk.splitTerminal.second { return second }
        return session
    }
    private var review: ReviewStore? { desk.current?.active }
    private var reviewing: Bool { desk.inspector && !desk.terminalFocus }
    private var pauseKeys: Bool {
        pendingSwitch != nil || savingBeforeSwitch || desk.tools.presented || voice.panelVisible || desk.pendingWeb != nil || desk.feedback.visible || sheet != nil || focusedTerminal.spcMenu != nil || showVoiceHistory || voice.showSettings ||
        focusedTerminal.monitor?.pinned == false || review?.naming != nil
    }
    private var cellWidth: CGFloat {
        let view = session.terminal
        let cols = view.terminalDimensions.cols
        return cols > 0 ? max(7, min(22, view.getOptimalFrameSize().width / CGFloat(cols))) : 11
    }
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

    private var fileTabs: ReviewTabContext? {
        guard reviewing, !pauseKeys, let review, !review.saving else { return nil }
        return ReviewTabContext(tabs: review.tabs, current: review.currentTab, select: review.select)
    }

    private var terminalTabs: TerminalTabContext? {
        let session = focusedTerminal
        guard !reviewing, !pauseKeys, session.selectingTabID == nil, let snapshot = session.keyboardTabStatus else { return nil }
        return TerminalTabContext(session: session, snapshot: snapshot)
    }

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
        // Keep both the terminal and the inspector out of the voice editor's
        // keyboard layout. The clear cover still shows their current contents.
        let presentingDraft = voice.panelVisible
        let keepGeometry = presentingDraft || desk.tools.presented
        NavigationStack {
            terminalContent
                .ignoresSafeArea(keepGeometry ? .keyboard : [], edges: .bottom)
                .navigationBarTitleDisplayMode(.inline)
        }
        .ignoresSafeArea(keepGeometry ? .keyboard : [], edges: .bottom)
        .fullScreenCover(isPresented: Binding(
            get: { presentingDraft }, set: { if !$0 && voice.phase == .editing { voice.minimize() } }
        )) {
            VoiceLayer(voice: voice, session: focusedTerminal)
                .foregroundStyle(WorkspaceTheme.text)
                .presentationBackground(.clear)
                .preferredColorScheme(.dark)
                .interactiveDismissDisabled()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            session.sceneActive(phase == .active)
            desk.splitTerminal.second?.sceneActive(phase == .active)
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
        #endif
    }

    private var workspaceTitle: String {
        let name = session.nativeStatus?.session ?? session.name
        return name.isEmpty || name == "main" ? server.displayName : "\(server.displayName) · \(name)"
    }

    private func openReview(_ target: TerminalLinkTarget? = nil, files: Bool = false, root: String? = nil) {
        guard !voice.panelVisible, focusedTerminal.state == .attached else { return }
        focusedTerminal.closeSPC()
        focusedTerminal.closeMonitor()
        if case .web(let url) = target {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
            return
        }
        if !files {
            #if os(iOS)
            restoreKeyboard = focusedTerminal.terminal.isFirstResponder
            _ = focusedTerminal.terminal.resignFirstResponder()
            #else
            focusedTerminal.terminal.window?.makeFirstResponder(nil)
            #endif
        }
        Task { await desk.open(session: focusedTerminal, id: server.id, target: target, projectRoot: root, files: files) }
    }

    private func toggleFiles() {
        if desk.sidebar && !desk.maximized { desk.sidebar = false; return }
        if desk.current != nil {
            desk.maximized = false
            desk.sidebar = true
        } else { openReview(files: true) }
    }

    private func toggleInspector() {
        if desk.current == nil { openReview(); return }
        desk.toggleInspector()
        if !desk.inspector {
            updateProjectWords()
            Task { @MainActor in restoreTerminalFocus() }
        }
    }

    private func updateProjectWords() {
        voice.projectWords = []
        guard let directory = focusedTerminal.nativeStatus?.activeDirectory, !directory.isEmpty,
              let profile = focusedTerminal.profile else { voice.context = nil; return }
        let server = profile.endpoint
        if voice.context?.directory != directory || voice.context?.server != server {
            voice.context = VoiceContext(server: server, directory: directory)
        }
        let name = (directory as NSString).lastPathComponent
        guard let review, review.remote.profile == focusedTerminal.profile,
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
        guard learnVoice || projectHints, let profile = focusedTerminal.profile,
              let cwd = focusedTerminal.nativeStatus?.activeDirectory, !cwd.isEmpty else { return nil }
        return VoiceContext(server: profile.endpoint, directory: cwd)
    }

    private func resolveVoiceProject() async {
        guard let context = projectLookup, let remote = focusedTerminal.reviewRemote else { return }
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
        guard !reviewing, !voice.panelVisible, focusedTerminal.state == .attached, sheet == nil else { return }
        #if os(macOS)
        focusedTerminal.terminal.window?.makeFirstResponder(focusedTerminal.terminal)
        #else
        if restoreKeyboard { _ = focusedTerminal.terminal.becomeFirstResponder() }
        #endif
    }

    private var workspaceConnection: UUID? {
        guard session.state == .attached, !session.clientName.isEmpty,
              !session.usesExternalStatus || session.nativeStatus != nil else { return nil }
        return session.connectionID
    }

    private var workspaceBindingKey: [String] {
        let mate = desk.splitTerminal.second
        return [workspaceConnection?.uuidString ?? "", session.clientName,
                mate?.state == .attached ? mate?.clientName ?? "" : "",
                desk.current?.id.uuidString ?? ""]
    }

    private var workspaceWatchKey: String {
        [desk.current?.id.uuidString ?? "", review?.remote.client ?? "",
         desk.owner(of: review?.remote.client)?.connectionID.uuidString ?? "",
         scenePhase == .background ? "sleep" : ""].joined(separator: "|")
    }

    private var workspacePanels: some View {
        ZStack {
            WorkspaceTheme.windowBackground.ignoresSafeArea()
            WorkspaceSplitContainer(desk: desk, cell: cellWidth) {
                if let review {
                    ReviewView(store: review, desk: desk, sidebarOnly: true).id(review.groupID)
                }
            } terminal: {
                terminalColumn
                    .simultaneousGesture(TapGesture().onEnded { desk.terminal() })
            } inspector: {
                if let project = desk.current { WorkspaceInspector(project: project, desk: desk).id(project.id) }
            }
            .allowsHitTesting(!voice.panelVisible)
            .accessibilityHidden(voice.panelVisible)
            if let project = desk.current {
                Color.clear.allowsHitTesting(false).modifier(TransferControls(transfer: project.transfer))
            }
        }
        .onChange(of: TaskInbox.shared.route, initial: true) { _, route in
            if let route, scenePhase == .active { follow(route) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let route = TaskInbox.shared.route { follow(route) }
        }
        .onChange(of: desk.handoffRequest?.id) { _, _ in
            guard let state = desk.handoffRequest else { return }
            desk.handoffRequest = nil
            guard desk.switchState == .ready, !savingBeforeSwitch, voice.phase == .idle else {
                desk.failure = String(localized: "Finish editing before switching sessions.")
                return
            }
            pendingTask = nil
            activate(server, sessionName: state.address.session)
            pendingRestore = (session.id, state)
        }
        .task(id: taskPollID) { await observeTasks() }
        .modifier(WorkbenchPresentation(desk: desk, session: focusedTerminal, serverID: server.id, voice: voice))
        .sheet(item: $desk.pendingWeb, onDismiss: presentOperation) { request in
            WebConsentSheet(request: request, desk: desk, serverID: server.id)
        }
        .sheet(isPresented: Binding(get: { desk.feedback.visible }, set: { desk.feedback.visible = $0 }), onDismiss: {
            let source = desk.terminal(for: desk.feedback.target) ?? focusedTerminal
            if desk.feedback.awaitingEditor, desk.feedback.target == source.voiceTarget {
                desk.splitTerminal.focus(source === desk.splitTerminal.second, primary: session)
            }
            desk.feedback.finishDismissal(session: source, voice: voice)
            presentOperation()
        }) {
            FeedbackSheet(board: desk.feedback, voice: voice, session: desk.terminal(for: desk.feedback.target) ?? focusedTerminal)
        }
        .onChange(of: pauseKeys, initial: true) { _, blocked in desk.shortcutsPaused = blocked }
        .onChange(of: pauseKeys || reviewing, initial: true) { _, blocked in
            session.terminalShortcutsPaused = blocked
            desk.splitTerminal.second?.terminalShortcutsPaused = blocked
        }
        .task(id: workspaceWatchKey) {
            guard #available(macOS 26, iOS 26, *), let project = desk.current,
                  scenePhase != .background, desk.owner(of: project.active.remote.client) != nil,
                  project.active.project?.canWatch == true else { return }
            await project.watch()
        }
        .task(id: workspaceBindingKey) {
            desk.primary = session
            guard workspaceConnection != nil else { return }
            await desk.reconnect(session, id: server.id)
        }
        .onChange(of: desk.current?.layout) { _, _ in desk.persist() }
        .onChange(of: desk.covered) { _, covered in
            if covered { desk.terminalFocus = false }
        }
        .onChange(of: reviewing) { _, active in
            guard active else { return }
            #if os(macOS)
            if focusedTerminal.terminal.window?.firstResponder === focusedTerminal.terminal {
                focusedTerminal.terminal.window?.makeFirstResponder(nil)
            }
            #else
            if focusedTerminal.terminal.isFirstResponder {
                restoreKeyboard = true
                _ = focusedTerminal.terminal.resignFirstResponder()
            }
            #endif
        }
    }

    private var guardedPanels: some View {
        workspacePanels
        .disabled(savingBeforeSwitch)
        .overlay { if savingBeforeSwitch { ProgressView("Saving Changes…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) } }
        .alert("Save changes before switching?", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } }
        ), presenting: pendingSwitch) { request in
            Button("Save All and Switch") {
                let original = desk
                savingBeforeSwitch = true
                Task {
                    defer { savingBeforeSwitch = false }
                    guard await original.saveBeforeSwitch(), desk === original else { return }
                    activate(request.server, sessionName: request.name, reconnect: request.reconnect)
                }
            }
            Button("Discard and Switch", role: .destructive) {
                activate(request.server, sessionName: request.name, reconnect: request.reconnect, discard: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("Unsaved files in all projects will be closed.")
            Text(verbatim: request.server.displayName + " · " + request.name)
        }
    }

    private var terminalStack: some View {
        guardedPanels
        .alert("Workspace", isPresented: Binding(get: { desk.failure != nil }, set: { if !$0 { desk.failure = nil } })) {
            Button("OK", role: .cancel) { desk.failure = nil }
        } message: { Text(desk.failure ?? "") }
        #if os(macOS)
        .overlay { VoiceLayer(voice: voice, session: focusedTerminal) }
        #endif
        .onAppear { voice.prepareMicrophone() }
        .onChange(of: voice.panelVisible) { _, visible in
            if visible {
                focusedTerminal.closeSPC()
                focusedTerminal.closeMonitor()
                #if os(macOS)
                if focusedTerminal.terminal.window?.firstResponder === focusedTerminal.terminal {
                    focusedTerminal.terminal.window?.makeFirstResponder(nil)
                }
                #else
                restoreKeyboard = focusedTerminal.terminal.isFirstResponder
                _ = focusedTerminal.terminal.resignFirstResponder()
                #endif
            } else {
                Task { @MainActor in restoreTerminalFocus() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                session.followUps.pause()
                desk.splitTerminal.second?.followUps.pause()
                focusedTerminal.closeSPC()
                if phase == .background || focusedTerminal.monitor?.pinned == false { focusedTerminal.closeMonitor() }
                voice.interrupt()
            }
        }
        .onChange(of: focusedTerminal.voiceTarget) { _, _ in voice.interrupt(); updateProjectWords() }
        .onChange(of: focusedTerminal.nativeStatus?.activeDirectory, initial: true) { _, _ in updateProjectWords() }
        .task(id: projectLookup) { await resolveVoiceProject() }
        .sheet(isPresented: $showVoiceHistory) { VoiceHistoryView(voice: voice, session: focusedTerminal) }
        .onChange(of: sheet?.id) { _, id in if id != nil { focusedTerminal.closeSPC(); focusedTerminal.closeMonitor(); voice.interrupt() } }
        #if os(macOS)
        .background(VoiceKeyMonitor(handle: handleVoiceKey))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { event in
            if let window = event.object as? NSWindow, window === focusedTerminal.terminal.window { focusedTerminal.closeSPC(); voice.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if let window = event.object as? NSWindow, window === focusedTerminal.terminal.window { voiceShortcut = .current }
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
        .onChange(of: session.nativeStatus) { old, current in
            if let restore = pendingRestore, restore.session == session.id, current?.session == restore.state.address.session {
                pendingRestore = nil
                let panel = WorkbenchPanel(desk: desk, session: session, serverID: server.id, voice: voice)
                Task {
                    do { try await restore.state.restore(panel) }
                    catch { panel.desk.failure = error.localizedDescription }
                }
            }
            if let pendingTask, current?.session == pendingTask.address.session { finishJump(pendingTask) }
        }
        .onChange(of: focusedTerminal.nativeStatus, initial: true) { old, current in
            if let current, let id = current.activeTabID,
               old?.activeTabID != id || old?.session != current.session || old?.version.epoch != current.version.epoch {
                desk.tools.remember(.terminal(current.session, current.version.epoch, id))
            }
        }
        .onChange(of: session.pendingLink) { _, link in
            if let link { session.pendingLink = nil; openReview(link.target) }
        }
        .navigationTitle(workspaceTitle)
        .toolbar {
            if session.state == .attached || desk.current != nil {
                ToolbarItem(placement: .navigation) {
                    Button("File Explorer", systemImage: "sidebar.left", action: toggleFiles)
                        .labelStyle(.iconOnly).tint(desk.sidebar ? WorkspaceTheme.accent : nil)
                        .keyboardShortcut("b", modifiers: .command).help("File Explorer")
                        .disabled(desk.busy)
                }
                ToolbarItem(placement: .navigation) {
                    Button("Quick Open", systemImage: "magnifyingglass") { desk.tools.show(.open) }
                        .labelStyle(.iconOnly).help("Quick Open")
                }
                ToolbarItem(placement: .navigation) {
                    WorkspaceTasks(desk: desk)
                }
                if !focusedTerminal.followUps.items.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Follow-up Queue", systemImage: "text.badge.plus") { desk.tools.show(.drafts) }
                            .labelStyle(.iconOnly).help("Follow-up Queue")
                    }
                }
            }
            if voice.phase == .minimized && (reviewing || session.keyboardTabStatus == nil) {
                ToolbarItem(placement: .primaryAction) {
                    VoiceRestoreButton(voice: voice, compact: true)
                }
            }
            if session.state == .attached, let path = focusedTerminal.nativeStatus?.activeDirectory {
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
                if !desk.covered, session.state == .attached {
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
                if !desk.feedback.items.isEmpty {
                    Button { desk.feedback.visible = true } label: {
                        Label("Review Notes", systemImage: "text.bubble.fill")
                    }.help("Review Notes")
                }
                if !desk.covered { serverMenu }
            }
            if session.state == .attached || desk.current != nil {
                ReviewSwitchItem(reviewing: desk.inspector, disabled: desk.busy, action: toggleInspector)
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
        .focusedSceneValue(\.terminalTabs, terminalTabs)
        .focusedSceneValue(\.reviewTabs, fileTabs)
        #if os(macOS)
        .background(ReviewTabKeys(tabs: fileTabs))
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
            if let action = afterPicker {
                afterPicker = nil
                action()
            }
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
        .onChange(of: operationIDs) { _, _ in presentOperation() }
        .onChange(of: desk.tools.presented || voice.panelVisible || pendingSwitch != nil || savingBeforeSwitch) { _, busy in
            if !busy { presentOperation() }
        }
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
            desk.persist()
            voice.interrupt()
            cancelDiscovery()
            desk.splitTerminal.close()
            #if os(macOS)
            session.close()
            #endif
        }
    }

    private var terminalColumn: some View {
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
    }

    private var terminalPane: some View {
        VStack(spacing: 0) {
            TerminalPairView(pair: desk.splitTerminal, primary: session) {
                terminalBody(session, primary: true)
            } other: { other in
                terminalBody(other, primary: false)
            }
            // Both panes belong to the same tab strip. Keep its height even
            // between snapshots, and scope popovers and actions to the focused client.
            if session.usesExternalStatus {
                Color.clear
                    #if os(iOS)
                    .frame(height: 44)
                    #else
                    .frame(height: 28)
                    .padding(.bottom, 8)
                    #endif
                    .overlay(alignment: .top) {
                        let owner = focusedTerminal
                        if let snapshot = owner.keyboardTabStatus {
                            NativeTerminalStatusBar(snapshot: snapshot, session: owner, voice: voice, split: { id, below in
                                desk.splitTerminal.open(id, below: below, primary: session)
                            })
                            .id(owner.id)
                            #if os(macOS)
                            .frame(height: 28)
                            #endif
                        }
                    }
                    .padding(.horizontal, 10)
            }
        }
    }

    private func terminalBody(_ session: TerminalSession, primary: Bool) -> some View {
        ZStack {
            TerminalSurface(terminal: session.terminal)
                .id(session.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
            if primary && session.state.canConnect {
                connectCard
            } else if primary && session.state == .connecting {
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
        let session = focusedTerminal
        guard sheet == nil, !voice.showSettings, !showVoiceHistory else { return false }
        let enabled = voice.panelVisible || (session.terminal.window?.firstResponder === session.terminal)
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
        TerminalKeyBar(session: focusedTerminal, voice: voice)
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
                                afterPicker = { openFromMenu(server, session: name) }
                                sheet = nil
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
        // Present the unsaved-files alert only after the picker has gone away.
        afterPicker = { openAfterPicker(choice, edited: edited) }
        sheet = nil
    }

    private func openAfterPicker(_ choice: SavedServer, edited: Bool) {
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

    private var taskPollID: String {
        let inbox = TaskInbox.shared
        return [server.id.uuidString, session.clientName, String(monitorSaved), String(inbox.refresh), catalog.servers.map(\.id.uuidString).joined(),
                scenePhase == .background ? "-" : "+", session.state == .attached ? "+" : "-",
                desk.tools.presented ? desk.tools.page.id : ""].joined(separator: "|")
    }

    private func observeTasks() async {
        guard scenePhase != .background, session.state == .attached else { return }
        let inbox = TaskInbox.shared
        let scope = monitorSaved ? catalog.servers : [server]
        let observer = UUID()
        inbox.subscribe(observer, to: Set(scope.map(\.id)))
        defer { inbox.unsubscribe(observer) }
        let sources = scope.compactMap { host -> (UUID, ReviewRemote)? in
            guard let remote = catalog.inspectRemote(host.id, current: server.id, using: session) else { return nil }
            return (host.id, remote)
        }
        while !Task.isCancelled {
            await withTaskGroup(of: Void.self) { group in
                for (id, remote) in sources { group.addTask { await inbox.fetch(id, remote) } }
                await group.waitForAll()
            }
            try? await Task.sleep(for: .seconds(desk.tools.presented && desk.tools.page == .tasks ? 3 : 10))
        }
    }

    private func follow(_ route: TaskRoute) {
        guard TaskInbox.shared.route == route else { return }
        TaskInbox.shared.route = nil
        guard let host = catalog.server(route.server) else { return }
        if server.id == host.id, session.nativeStatus?.session == route.address.session {
            finishJump(route)
            return
        }
        guard desk.switchState == .ready, !savingBeforeSwitch, !voice.panelVisible else {
            desk.failure = String(localized: "Finish editing before switching sessions.")
            return
        }
        pendingTask = route
        activate(host, sessionName: route.address.session)
    }

    private func finishJump(_ route: TaskRoute) {
        pendingTask = nil
        guard let remote = session.reviewRemote, let snapshot = session.nativeStatus,
              route.server == server.id, route.address.session == snapshot.session,
              snapshot.tabs.contains(where: { $0.id == route.address.tab }) else {
            desk.failure = String(localized: "Task no longer available")
            return
        }
        Task { [weak current = session] in
            do {
                let task = try await remote.tool("taskDetail", route.address, as: TerminalTask.self)
                guard task.address == route.address, session === current,
                      session.nativeStatus?.version.epoch == snapshot.version.epoch else { return }
                TaskInbox.shared.settings[route.id, default: .init()].seen = task.event
                desk.terminal()
                if let mate = desk.splitTerminal.second, mate.nativeStatus?.activeTabID == task.tab {
                    desk.splitTerminal.focus(true, primary: session)
                    #if os(macOS)
                    mate.terminal.window?.makeFirstResponder(mate.terminal)
                    #endif
                } else {
                    desk.splitTerminal.focus(false, primary: session)
                    session.selectTab(task.tab, epoch: snapshot.version.epoch)
                }
            } catch { desk.failure = String(localized: "Task no longer available") }
        }
    }

    private func activate(_ choice: SavedServer, sessionName: String, reconnect: Bool = false, discard: Bool = false) {
        if reconnect || serverID != choice.id || session.name != sessionName ||
            (session.profile != nil && session.profile != choice.profile) {
            switch desk.switchState {
            case .detached:
                desk.failure = String(localized: "Close separate editor windows before switching sessions.")
                return
            case .saving:
                desk.failure = String(localized: "Wait for files to finish saving before switching sessions.")
                return
            case .drafts where !discard:
                pendingSwitch = SwitchRequest(server: choice, name: sessionName, reconnect: reconnect)
                return
            default: break
            }
            pendingRestore = nil
            session.close()
            desk.persist()
            desk.splitTerminal.close()
            desk = WorkspaceDesk()
            let queue = session.followUps
            session = TerminalSession(name: sessionName)
            session.followUps = queue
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

    private var operationIDs: [UUID?] { [session.operations.first?.id, desk.splitTerminal.second?.operations.first?.id] }

    private func presentOperation() {
        guard sheet == nil, pendingSwitch == nil, !savingBeforeSwitch, desk.pendingWeb == nil, !desk.feedback.visible, !desk.tools.presented,
              !voice.panelVisible else { return }
        while let (source, operation) = desk.nextOperation() {
            if operation.offer.action != .web {
                sheet = .operation(operation)
                return
            }
            desk.receiveWeb(operation, session: source)
            if desk.pendingWeb != nil { return }
        }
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
