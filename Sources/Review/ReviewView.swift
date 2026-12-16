import PDFKit
import SwiftUI

struct ReviewView: View {
    @Bindable var store: ReviewStore
    let close: () -> Void
    @State private var sidebar: Bool?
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
    @State private var focus = false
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

    private var modeControl: some View {
        ReviewSegments(
            values: store.modes, selection: Binding(get: { store.mode }, set: store.show),
            symbol: { mode in
                switch mode {
                case .source: "chevron.left.forwardslash.chevron.right"
                case .preview: "eye"
                case .diff: "plus.forwardslash.minus"
                }
            },
            title: { $0.title }
        )
        .frame(width: CGFloat(store.modes.count) * (ReviewMetrics.hit + 8) + 6)
    }

    @ToolbarContentBuilder
    private func controls(shown: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            if focus {
                Button("Exit Focus Mode", systemImage: "arrow.down.right.and.arrow.up.left") { focus = false }
                    .labelStyle(.iconOnly).help("Exit Focus Mode")
            } else {
                Button("File Explorer", systemImage: "sidebar.left") { sidebar = !shown }
                    .labelStyle(.iconOnly).tint(shown ? ReviewMetrics.accent : nil).help("File Explorer")
            }
        }
        if !store.editing && !store.file.isEmpty && store.modes.count > 1 {
            let modes = ToolbarItem(placement: .principal) { modeControl }
            if #available(macOS 26, iOS 26, *) {
                modes.sharedBackgroundVisibility(.hidden)
            } else {
                modes
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if store.editing {
                Button("Cancel", systemImage: "xmark") {
                    finishInput()
                    if store.draft != store.source { discard = true } else { cancelEdit() }
                }.labelStyle(.iconOnly).help("Cancel Editing").disabled(store.saving)
                Button("Save", systemImage: "checkmark") {
                    finishInput()
                    Task { await store.save() }
                }.labelStyle(.iconOnly).keyboardShortcut("s").help("Save").disabled(store.saving)
            } else if !focus {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refresh(reset: true) } }
                    .labelStyle(.iconOnly).help("Refresh")
                options
            }
        }
        ReviewSwitchItem(reviewing: true, disabled: store.saving) {
            finishInput()
            close()
        }
    }

    private var workspace: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 840
            let shown = !focus && (sidebar ?? wide)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if shown && wide {
                        tree(wide)
                    }
                    document(availableWidth: geo.size.width - (shown && wide ? 268 : 0)).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if shown && !wide {
                    Color.black.opacity(0.48).onTapGesture { sidebar = false }
                    tree(wide).transition(reduceMotion ? .opacity : .move(edge: .leading))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: shown)
            .toolbar { controls(shown: shown) }
            .onChange(of: wide) { sidebar = nil }
        }
        .background(Color(white: 0.075).ignoresSafeArea())
        .foregroundStyle(.primary).preferredColorScheme(.dark)
        .onChange(of: search) { jump = nil }
        .onChange(of: store.currentTab) {
            if store.currentTab == nil { sidebar = true }
            jump = nil
            finding = false
            autoRefresh = false
            width = .infinity
        }
        .onChange(of: store.revision) { if jump != nil { jump = nil } }
    }

    #if os(macOS)
    private var tabContext: ReviewTabContext? {
        guard !store.saving else { return nil }
        return ReviewTabContext(tabs: store.tabs, current: store.currentTab, select: selectTab)
    }
    #endif

    var body: some View {
        workspace
        .disabled(store.saving)
        #if os(macOS)
        .focusedSceneValue(\.reviewTabs, tabContext)
        .background(ReviewTabKeys(tabs: tabContext))
        #endif
        .alert(
            "Code Review",
            isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })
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
            isPresented: Binding(get: { store.naming != nil }, set: { if !$0 { store.naming = nil } }),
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
                    store.dev(p)
                    sidebar = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only local ports allowed by the server are accessible. Enable scripts manually for interactive pages.")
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
        .task(id: autoRefresh) {
            guard autoRefresh else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(4))
                    guard store.mode == .preview, !store.editing, !store.loading else { continue }
                    if store.port != 0 {
                        store.revision = UUID()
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

    private func selectTab(_ tab: ReviewTab) {
        guard store.currentTab != tab else { return }
        finishInput()
        store.select(tab)
    }

    private func closeTabs(_ targets: Set<ReviewTab>) {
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
            Button("Focus Mode", systemImage: "arrow.up.left.and.arrow.down.right") { focus = true }
            if store.project?.git == true {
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
            Image(systemName: "ellipsis")
        }.menuIndicator(.hidden)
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
                values: [false, true], selection: $store.onlyChanges,
                symbol: { $0 ? "arrow.triangle.branch" : "folder" },
                badge: { $0 ? store.changes.count : nil },
                title: { $0 ? String(localized: "Changes \(store.changes.count)") : String(localized: "Files") }
            ).padding(.horizontal, 12)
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
                                store.open(row.id, preferDiff: store.onlyChanges)
                                if !wide { sidebar = false }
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
        .frame(width: 268).background(Color(white: 0.115))
        .buttonStyle(.plain).disabled(store.saving)
    }

    private func tabBar(availableWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ReviewTabs(store: store, select: selectTab, close: closeTabs, requestDelete: requestDelete)
            if !store.editing && !store.readFailed {
                HStack(spacing: 0) {
                    if store.mode == .diff && availableWidth > 570 {
                        HStack(spacing: 8) {
                            Text("+\(store.diff.added)").foregroundStyle(.green)
                            Text("−\(store.diff.removed)").foregroundStyle(.red)
                        }.font(.caption.monospacedDigit().bold()).padding(.trailing, 10)
                    }
                    if store.mode != .preview {
                        icon("magnifyingglass", String(localized: "Find"), active: finding) { finding.toggle() }
                            .keyboardShortcut("f", modifiers: .command)
                        if store.mode == .diff {
                            if !finding {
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
                }.fixedSize().padding(.trailing, 8).disabled(store.loading)
            }
        }
        .frame(height: 48)
        .background(Color(white: 0.105), ignoresSafeAreaEdges: [])
    }

    private func document(availableWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !focus && !store.tabs.isEmpty {
                tabBar(availableWidth: availableWidth)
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
        if store.ext == "pdf" {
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
