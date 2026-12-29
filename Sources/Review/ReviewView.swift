import PDFKit
import SwiftUI

struct ReviewView: View {
    @Bindable var store: ReviewStore
    let desk: WorkspaceDesk
    var sidebarOnly = false
    var standalone = false
    private var handlesAlerts: Bool { standalone || (sidebarOnly ? !desk.inspector : true) }
    private var focused: Bool {
        standalone || (!sidebarOnly && !desk.terminalFocus && desk.current?.active === store && !desk.shortcutsPaused)
    }
    @State private var search = ""
    @State private var finding = false
    @State private var jump: NSRange?
    @State private var jumpID = 0
    @State private var port = "5173"
    @State private var askPort = false
    @State private var discard = false
    @State private var closing = Set<ReviewTab>()
    @State private var confirmClose = false
    @State private var deletion: ReviewNode?
    @State private var checkpoint = false
    @State private var width: CGFloat = .infinity
    @State private var autoRefresh = false
    @State private var filter = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func icon(_ name: String, _ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { glyph(name) }
            .buttonStyle(ReviewToolStyle(active: active))
            .accessibilityLabel(label).help(label)
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 15, weight: .medium))
            .frame(width: ReviewMetrics.hit, height: ReviewMetrics.control)
            .contentShape(Rectangle())
    }

    private var workspace: some View {
        GeometryReader { geo in
            if sidebarOnly {
                tree(!desk.drawer)
            } else {
                document(availableWidth: geo.size.width).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(white: 0.075))
        .foregroundStyle(.primary).preferredColorScheme(.dark)
        .onChange(of: search) { jump = nil }
        .onChange(of: store.currentTab) {
            jump = nil
            finding = false
            autoRefresh = false
            width = .infinity
        }
        .onChange(of: store.revision) { if jump != nil { jump = nil } }
        .onChange(of: store.jumpSerial, initial: true) { _, _ in
            if let range = store.linkedRange { jump = range; jumpID += 1 }
        }
    }

    var body: some View {
        workspace
        .disabled(store.saving)
        .alert(
            "Code Review",
            isPresented: Binding(get: { handlesAlerts && store.error != nil }, set: { if !$0 { store.error = nil } })
        ) {
            Button("OK") { store.error = nil }
        } message: {
            Text(store.error ?? "")
        }
        .alert(
            deletion?.dir == true ? String(localized: "Delete this folder and all its contents?") : String(localized: "Delete this file?"),
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
            presenting: deletion
        ) { row in
            Button("Delete Permanently", role: .destructive) {
                Task { await store.delete(row) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            let path = store.project?.absolutePath(for: row.id) ?? row.id
            Text("This will permanently delete the following item from the server. It can’t be undone.\n\n\(path)")
        }
        .alert(
            store.naming?.title ?? "",
            isPresented: Binding(get: { handlesAlerts && store.naming != nil }, set: { if !$0 { store.naming = nil } }),
            presenting: store.naming
        ) { action in
            TextField("Name", text: $store.proposedName)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button(action.confirm) {
                let name = store.proposedName
                finishInput()
                Task { await store.perform(action, name: name) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!ReviewNode.validName(store.proposedName) ||
                      action.source?.id == action.destination(store.proposedName).id)
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(verbatim: store.project?.absolutePath(for: action.folder) ?? action.folder)
        }
        .alert("Preview Remote Development Server", isPresented: $askPort) {
            TextField("Port", text: $port)
            Button("Open") {
                if let p = UInt16(port), p > 0 {
                    store.workspace?.openPort(p)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only local ports allowed by the server are accessible.")
        }
        .alert("Discard unsaved changes?", isPresented: $discard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) {
                // Let SwiftUI dismiss the prompt before replacing the active editor.
                Task { @MainActor in cancelEdit() }
            }
        }
        .alert("Discard unsaved changes and close?", isPresented: $confirmClose) {
            Button("Cancel", role: .cancel) {}
            Button("Discard and Close", role: .destructive) {
                store.close(closing, discardingDrafts: true)
            }
        } message: {
            Text(store.tabs.filter { closing.contains($0) && store.isDirty($0) }.map(\.path).joined(separator: "\n"))
        }
        .alert("Create a checkpoint?", isPresented: $checkpoint) {
            Button("Create Checkpoint") { Task { await store.checkpoint() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This saves the current project in the remote Git object database, including new files that Git doesn’t ignore. It leaves commits and the staging area unchanged. Comparisons include changes by everyone.")
        }
        .sheet(isPresented: Binding(get: { !sidebarOnly && store.externalText != nil },
                                    set: { if !$0 { store.externalText = nil } })) {
            VStack {
                HStack {
                    Text(store.file).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Done") { store.externalText = nil }
                }
                HStack(alignment: .top) {
                    comparisonColumn("Your Draft", store.draft)
                    Divider()
                    comparisonColumn("On Server", store.externalText ?? "")
                }
            }.padding().frame(minWidth: 310, minHeight: 300)
        }
        .task(id: autoRefresh) {
            guard autoRefresh else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(4))
                    guard store.mode == .preview, !store.editing, !store.loading else { continue }
                    if store.port != 0 {
                        store.browser?.refresh(store.remote)
                        continue
                    }
                    let path = store.file
                    let bytes = try await store.remote.fetch("read", path)
                    try Task.checkCancellation()
                    if store.file == path && store.mode == .preview && store.bytes != bytes {
                        await store.refresh()
                    }
                } catch { return }
            }
        }
    }

    private func comparisonColumn(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).bold()
            ScrollView { Text(verbatim: text).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
        }.frame(maxWidth: .infinity)
    }

    private func selectTab(_ tab: ReviewTab) {
        if !standalone { desk.focus(store) }
        guard store.currentTab != tab else { return }
        finishInput()
        store.select(tab)
    }

    private func closeTabs(_ requested: Set<ReviewTab>) {
        let targets = requested.subtracting(store.pinned)
        guard !targets.isEmpty else { return }
        if let current = store.currentTab, targets.contains(current) { finishInput() }
        if targets.contains(where: store.isDirty) {
            closing = targets
            confirmClose = true
        } else {
            store.close(targets)
        }
    }

    private func requestDelete(_ row: ReviewNode) {
        finishInput()
        if let reason = store.deletionError(for: row) {
            store.error = reason
        } else {
            deletion = row
        }
    }

    private func finishInput() {
        // Commit marked text and release the keyboard before replacing the editor.
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #else
        NSApp.keyWindow?.makeFirstResponder(nil)
        #endif
    }

    private func cancelEdit() {
        store.editing = false
        store.revision = UUID()
    }
    private var options: some View {
        Menu {
            if !standalone {
                Button(desk.maximized ? "Exit Focus Mode" : "Focus Mode",
                       systemImage: desk.maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    desk.maximized.toggle()
                }
            }
            if store.mode != .preview {
                Button("Add Selected Lines", systemImage: "text.bubble") {
                    desk.feedback.addSelection(store, to: desk.session?.voiceTarget)
                }.disabled(store.loading || store.source.isEmpty)
            }
            Button("Refresh", systemImage: "arrow.clockwise") {
                if let browser = store.browser { browser.refresh(store.remote) }
                else { Task { await store.refresh(reset: true) } }
            }
            if let project = store.workspace, !standalone, project.groups.count > 1 {
                Button("Switch Group", systemImage: "rectangle.split.2x1") {
                    if let other = project.groups.first(where: { $0 !== store }) { desk.focus(other) }
                }
                Button(project.stacked ? "Arrange Side by Side" : "Stack Vertically", systemImage: "rectangle.2.swap") {
                    project.stacked.toggle()
                }.disabled(project.stacked ? !project.canTile : !project.canStack)
            }
            if store.project?.git == true {
                if let desk = store.workspace?.desk {
                    Button("Source Control", systemImage: "arrow.triangle.branch") { desk.tools.show(.git) }
                    Button("Parallel Tasks", systemImage: "square.stack.3d.up") { desk.tools.show(.runs) }
                }
                Button("Create Checkpoint", systemImage: "camera") { checkpoint = true }.disabled(store.hasDrafts)
                comparison
            }
            Button("Development Server", systemImage: "network") { askPort = true }
            if store.mode == .preview && !store.binary {
                if store.base != "last" { Toggle("Auto Refresh", isOn: $autoRefresh) }
                if store.isHTML || store.port != 0 || store.ext == "svg" {
                    Toggle("Allow JavaScript on This Page", isOn: $store.scriptsEnabled)
                    Picker("Page Width", selection: $width) {
                        Text("Fit to Window").tag(CGFloat.infinity)
                        Text("Phone").tag(CGFloat(390))
                        Text("Tablet").tag(CGFloat(756))
                        Text("Desktop").tag(CGFloat(1280))
                    }
                }
            }
        } label: {
            glyph("ellipsis")
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("More Actions").help("More Actions")
    }

    private var comparison: some View {
        Picker(
            "Compare Changes",
            selection: Binding(
                get: { store.base }, set: { new in Task { await store.refresh(base: new) } })
        ) {
            Text("Working Tree").tag("HEAD")
            Text("Last Commit").tag("last")
            if let snapshot = store.snapshot { Text("Since Checkpoint").tag(snapshot) }
        }.disabled(store.hasDrafts || store.editing)
    }
    private func tint(_ status: String?) -> Color {
        switch status {
        case "M": .orange
        case "A", "U": .green
        case "D": .red
        case "R": .blue
        default: .primary
        }
    }
    private func tree(_ wide: Bool) -> some View {
        VStack(spacing: 10) {
            ReviewSegments(
                values: WorkspaceSidebarTab.allCases, selection: Binding(
                    get: { desk.section }, set: { desk.section = $0; store.onlyChanges = $0 == .changes }),
                symbol: { $0.systemImage },
                badge: { $0 == .changes ? store.changes.count : nil },
                title: { $0.title }
            ).padding(.horizontal, 10)
            if desk.section == .ports, let project = store.workspace {
                WorkspacePorts(project: project)
            } else {
            HStack(spacing: 4) {
                ReviewSearchField(title: String(localized: "Filter Files"), text: $filter)
                if store.canManageFiles && !store.onlyChanges {
                    Menu {
                        ReviewFileActions(store: store, row: nil)
                    } label: {
                        glyph("ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Project Root").help("Project Root")
                }
            }
            .padding(.horizontal, 12)
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(
                        store.visible.filter {
                            filter.isEmpty || $0.id.localizedCaseInsensitiveContains(filter)
                        }
                    ) { row in
                        Button {
                            if row.dir {
                                store.toggle(row.id)
                            } else {
                                finishInput()
                                store.workspace?.openFile(row.id, diff: store.onlyChanges)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if row.dir {
                                    let expanded = store.isExpanded(row.id)
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.secondary).frame(width: 10)
                                    ReviewFileIcon.folder(expanded: expanded)
                                } else {
                                    ReviewFileIcon.file(row.name).padding(.leading, 16)
                                }
                                Text(row.name).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                if let flag = store.changes[row.id] {
                                    Text(flag).font(.caption.monospaced().bold())
                                }
                                if store.directories.contains(row.id) {
                                    Circle().fill(.orange).frame(width: 6, height: 6)
                                }
                            }
                            .foregroundStyle(tint(store.changes[row.id]))
                            .opacity(store.isCut(row) ? 0.45 : 1)
                            .opacity(row.ignored && store.changes[row.id] == nil && !store.directories.contains(row.id)
                                ? (store.file == row.id ? 0.8 : 0.5) : 1)
                            .padding(
                                .leading, 8 + CGFloat(min(row.depth, 6)) * 14
                            ).padding(.trailing, 10)
                            .frame(height: ReviewMetrics.rowHeight).background(
                                store.file == row.id ? Color.blue.opacity(0.28) : .clear,
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(WorkspaceRowStyle(radius: 5))
                        .accessibilityAddTraits(store.file == row.id ? .isSelected : [])
                        .help(row.id)
                        .receiveFiles(store, folder: row.dir ? row.id : row.parent)
                        .reviewPathMenu(
                            row.id, store: store, directory: row.dir,
                            onDelete: store.base == "last" || (store.onlyChanges && (row.dir || store.changes[row.id] == "D"))
                                ? nil : { requestDelete(row) }
                        )
                    }
                    if !filter.isEmpty && !store.visible.contains(where: {$0.id.localizedCaseInsensitiveContains(filter)}) {
                        Text("No Matching Files").foregroundStyle(.secondary).padding()
                    } else if store.onlyChanges && store.changes.isEmpty {
                        Text("No Changes").foregroundStyle(.secondary).padding()
                    }
                }.padding(.horizontal, 7)
            }
            .receiveFiles(store, folder: "")
            }
            Divider()
            HStack {
                Image(systemName: "arrow.triangle.branch")
                Text(store.project?.branch ?? "").lineLimit(1)
                if store.saving { ProgressView().controlSize(.small) }
                Spacer()
                if store.project?.git == true {
                    Menu { comparison } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .frame(width: ReviewMetrics.hit, height: ReviewMetrics.hit)
                            .contentShape(Rectangle())
                    }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("Compare Changes").accessibilityValue(store.baseName).help(store.baseName)
                }
            }.padding(.horizontal, 14).padding(.bottom, 4).font(.callout)
        }
        .font(.system(size: 14))
        .padding(.top, (48 - ReviewMetrics.control) / 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(white: 0.115))
        .onChange(of: desk.section, initial: true) { _, value in store.onlyChanges = value == .changes }
        .buttonStyle(.plain).disabled(store.saving)
    }

    private func tabBar(availableWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ReviewTabs(store: store, select: selectTab, close: closeTabs, requestDelete: requestDelete)
            if store.editing {
                icon("xmark", String(localized: "Cancel Editing")) {
                    finishInput()
                    if store.draft != store.source { discard = true } else { cancelEdit() }
                }
                icon("checkmark", String(localized: "Save"), active: true) {
                    finishInput()
                    Task { await store.save() }
                }.keyboardShortcut(focused ? KeyboardShortcut("s") : nil)
            } else if !store.readFailed {
                HStack(spacing: 0) {
                    if store.mode == .diff && availableWidth > 710 {
                        HStack(spacing: 8) {
                            Text("+\(store.diff.added)").foregroundStyle(.green)
                            Text("−\(store.diff.removed)").foregroundStyle(.red)
                        }.font(.caption.monospacedDigit().bold()).padding(.trailing, 10)
                    }
                    if store.mode != .preview {
                        icon("magnifyingglass", String(localized: "Find"), active: finding) { finding.toggle() }
                            .keyboardShortcut(focused ? KeyboardShortcut("f") : nil)
                        if store.mode == .diff {
                            if !finding && availableWidth >= 540 {
                                HStack(spacing: 0) {
                                    icon("chevron.up", String(localized: "Previous Change")) { move(false) }
                                    Divider().frame(height: 15)
                                    icon("chevron.down", String(localized: "Next Change")) { move(true) }
                                }.background(.white.opacity(0.06), in: Capsule())
                                .disabled(store.diff.hunks.isEmpty)
                                .padding(.leading, 5)
                            }
                        } else if store.base != "last" && store.bytes.count <= 2 << 20 {
                            icon("pencil", String(localized: "Edit")) {
                                store.draft = store.source
                                store.editing = true
                                finding = false
                            }.disabled(store.loading)
                        }
                    }
                }.fixedSize().disabled(store.loading)
            }
            if !store.editing {
                if store.mode != .preview && availableWidth > 500 && !store.readFailed {
                    icon("text.bubble", String(localized: "Add Selected Lines")) {
                        desk.feedback.addSelection(store, to: desk.session?.voiceTarget)
                    }.disabled(store.loading)
                }
                if store.modes.count > 1 {
                    Menu {
                        ForEach(store.modes, id: \.self) { mode in
                            Button { store.show(mode) } label: {
                                if mode == store.mode { Label(mode.title, systemImage: "checkmark") }
                                else { Text(mode.title) }
                            }
                        }
                    } label: {
                        glyph(store.mode == .diff ? "plus.forwardslash.minus" : store.mode == .preview ? "eye" : "chevron.left.forwardslash.chevron.right")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Display Mode").help(store.mode.title)
                }
                options
            }
        }
        .padding(.trailing, 4)
        .frame(height: 48)
        .background(Color(white: 0.105), ignoresSafeAreaEdges: [])
    }

    private func document(availableWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !store.tabs.isEmpty {
                tabBar(availableWidth: availableWidth)
                    .overlay(alignment: .bottom) {
                        if focused && store.workspace?.groups.count == 2 {
                            Rectangle().fill(WorkspaceTheme.accent.opacity(0.35)).frame(height: 1)
                        }
                    }
            }
            if let browser = store.browser { BrowserTools(browser: browser, desk: desk, group: store) }
            if let tab = store.currentTab, store.conflicts.contains(tab) && store.editing {
                HStack {
                    Text("Changed on server").foregroundStyle(.orange)
                    Spacer()
                    Button("Compare") { Task { await store.compareExternal() } }
                }.font(.callout).padding(8)
            }
            // Center short previews and error messages within the space below the tabs.
            documentContent.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var documentContent: some View {
        VStack(spacing: 0) {
            if store.loading && !store.refreshingDocument {
                ProgressView()
            } else if store.readFailed {
                ContentUnavailableView(
                    "Couldn’t Open File", systemImage: "doc.badge.ellipsis", description: Text("Choose another file or switch modes and try again."))
            } else if store.file.isEmpty {
                ContentUnavailableView(
                    "Select a File", systemImage: "sidebar.left", description: Text("Open a file or change from the sidebar."))
            } else {
                if finding && !store.editing && store.mode != .preview {
                    HStack(spacing: 4) {
                        ReviewSearchField(title: String(localized: "Find in File"), text: $search, autofocus: true,
                            submit: { move(true) }, dismiss: { finding = false })
                        icon("chevron.up", String(localized: "Previous Match")) { move(false) }.disabled(search.isEmpty)
                        icon("chevron.down", String(localized: "Next Match")) { move(true) }.disabled(search.isEmpty)
                        icon("xmark", String(localized: "Close Find")) { finding = false }
                    }.padding(.horizontal, 12).padding(.vertical, 5)
                    Divider()
                }
                if store.mode == .preview {
                    preview.id(store.revision.uuidString + String(store.scriptsEnabled))
                } else {
                    ReviewEditor(store: store, jump: jump, jumpID: jumpID).id(store.revision)
                }
            }
        }
    }

    private func move(_ forward: Bool) {
        let string = store.source as NSString
        if !finding {
            let hunks = store.diff.hunks
            if let current = jump, let index = hunks.firstIndex(of: current) {
                jump = hunks[(index + (forward ? 1 : hunks.count - 1)) % hunks.count]
            } else {
                jump = forward ? hunks.first : hunks.last
            }
            jumpID += 1
            return
        }
        guard !search.isEmpty else { return }
        let target = search
        var flags: NSString.CompareOptions = [.caseInsensitive]
        if !forward { flags.insert(.backwards) }
        let start = min(
            string.length, forward ? jump.map(NSMaxRange) ?? 0 : jump?.location ?? string.length)
        let range =
            forward
            ? NSRange(location: start, length: string.length - start)
            : NSRange(location: 0, length: start)
        var match = string.range(of: target, options: flags, range: range)
        if match.location == NSNotFound { match = string.range(of: target, options: flags) }
        if match.location != NSNotFound {
            jump = match
            jumpID += 1
        }
    }
    @ViewBuilder private var preview: some View {
        if store.tabular {
            TablePreview(store: store)
        } else if store.ext == "pdf" {
            ReviewPDF(data: store.bytes)
        } else if store.binary {
            #if os(macOS)
                if let image = NSImage(data: store.bytes) {
                    Image(nsImage: image).resizable().scaledToFit()
                }
            #else
                if let image = UIImage(data: store.bytes) {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            #endif
        } else if store.port > 0 || (store.isHTML && store.base != "last" && store.project?.canPreview == true) {
            if width.isFinite {
                ScrollView(.horizontal) { WorkspaceBrowserView(group: store).frame(width: width) }
            } else { WorkspaceBrowserView(group: store) }
        } else if width.isFinite {
            ScrollView(.horizontal) { ReviewPreview(store: store).frame(width: width) }
        } else {
            ReviewPreview(store: store)
        }
    }
}

private struct ReviewPDF {
    let data: Data
    func make() -> PDFView {
        let view = PDFView()
        view.document = PDFDocument(data: data)
        view.autoScales = true
        return view
    }
}
#if os(macOS)
    extension ReviewPDF: NSViewRepresentable {
        func makeNSView(context: Context) -> PDFView { make() }
        func updateNSView(_ view: PDFView, context: Context) {}
    }
#else
    extension ReviewPDF: UIViewRepresentable {
        func makeUIView(context: Context) -> PDFView { make() }
        func updateUIView(_ view: PDFView, context: Context) {}
    }
#endif
