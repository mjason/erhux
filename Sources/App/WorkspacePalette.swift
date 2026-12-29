import SwiftUI

struct WorkspacePalette: View {
    let panel: WorkbenchPanel
    let page: WorkbenchPage
    @State private var filter = FileSearch()
    @State private var response = FileSearch.Response()
    @State private var selection: WorkbenchTarget?
    @State private var loaded: Request?
    @State private var pendingSubmit: Request?
    @State private var history: [AgentHistory.Record] = []
    @State private var loading = false
    @FocusState private var searching: Bool
    private var desk: WorkspaceDesk { panel.desk }
    private var location: (String, Int?) { page == .open ? FileSearch.location(filter.query) : (filter.query, nil) }
    private var search: FileSearch {
        FileSearch(query: location.0, ignored: filter.ignored, sensitive: filter.sensitive)
    }
    private var request: Request {
        Request(search: search, line: location.1, root: desk.current?.id, client: desk.current?.active.remote.client)
    }
    private struct Row: Identifiable {
        let id: WorkbenchTarget
        let title: String
        let detail: String
        let icon: String
        var path: String? {
            switch id {
            case .document(_, let tab) where tab.port == 0: tab.path
            case .location(let path, _): path
            default: nil
            }
        }
        init(_ id: WorkbenchTarget, _ title: String, _ detail: String, _ icon: String) {
            self.id = id
            self.title = title
            self.detail = detail
            self.icon = icon
        }
    }
    private var localRows: [Row] {
        var rows: [Row] = []
        if page == .actions {
            rows += WorkbenchPage.allCases.filter { $0 != .actions }.map { Row(.tool($0), $0.name, "", $0.icon) }
            for tab in WorkspaceSidebarTab.allCases {
                rows.append(Row(.action(tab.rawValue), tab.title, "", tab.systemImage))
            }
            return rows + [
                Row(.action("focus"), String(localized: "Toggle Inspector"), "", "sidebar.right"),
                Row(.action("terminal"), String(localized: "Return to Terminal"), "", "terminal"),
                Row(.action("monitor"), String(localized: "Host Resources"), "", "waveform.path.ecg"),
                Row(.action("notes"), String(localized: "Review Notes"), "", "text.bubble"),
                Row(.action("checkpoint"), String(localized: "Create Checkpoint"), "", "camera"),
            ]
        }
        if let status = panel.session.keyboardTabStatus {
            for (i, tab) in status.tabs.enumerated() {
                let detail = [tab.activity?.description, tab.cwd ?? status.session].compactMap { $0 }.joined(
                    separator: "  ·  ")
                rows.append(
                    Row(
                        .terminal(status.session, status.version.epoch, tab.id), status.tabTitle(at: i),
                        detail, panel.session.tabStyles.style(status, tab.id).icon ?? "terminal"))
            }
        }
        for project in desk.projects {
            rows.append(Row(.project(project.id), project.sourceName, project.active.remote.root, "folder"))
            for group in project.all {
                for tab in group.tabs {
                    rows.append(
                        Row(
                            .document(project.id, tab), tab.name,
                            FileSearch.folder(tab.path, project: project.sourceName),
                            tab.port > 0 ? "globe" : "doc"))
                }
            }
        }
        let order = panel.tools.recent
        if page == .recent {
            for case .document(let id, let tab) in order where !rows.contains(where: { $0.id == .document(id, tab) }) {
                if let p = desk.projects.first(where: { $0.id == id }) {
                    rows.append(
                        Row(.document(id, tab), tab.name, FileSearch.folder(tab.path, project: p.sourceName), "clock"))
                }
            }
            return order.compactMap { key in rows.first { $0.id == key } }
        }
        return rows.sorted { (order.firstIndex(of: $0.id) ?? Int.max) < (order.firstIndex(of: $1.id) ?? Int.max) }
    }
    private var results: [Row] {
        var rows: [Row] = []
        var seen = Set<WorkbenchTarget>()
        let query = location.0
        if let line = location.1, query.isEmpty,
            let tab = desk.current?.active.currentTab, tab.port == 0
        {
            return [Row(.location(tab.path, line), tab.name + ":" + String(line), tab.path, "doc.text")]
        }
        if page != .grep {
            for row in localRows {
                var candidate = row
                var searchable = row.title + " " + row.detail
                if case .document(let id, let tab) = row.id {
                    searchable = row.detail + " " + tab.path
                    if let line = location.1, id == desk.current?.id, tab.port == 0, !query.isEmpty {
                        candidate = Row(.location(tab.path, line), "\(tab.name):\(line)", row.detail, row.icon)
                    } else if location.1 != nil {
                        continue
                    }
                } else if location.1 != nil {
                    continue
                }
                guard FileSearch.matches(query, searchable), seen.insert(candidate.id).inserted else { continue }
                rows.append(candidate)
            }
        }
        // Results can arrive after the query or project changed. Never submit an older hit.
        guard loaded == request else { return rows }
        for hit in response.items {
            let n = hit.line ?? location.1
            if let p = desk.current, n == nil, seen.contains(.document(p.id, ReviewTab(hit.path))) { continue }
            let id = WorkbenchTarget.location(hit.path, n)
            guard seen.insert(id).inserted else { continue }
            let file = (hit.path as NSString).lastPathComponent + (n.map { ":\($0)" } ?? "")
            let detail =
                hit.text == nil
                ? FileSearch.folder(hit.path, project: desk.current?.sourceName ?? "")
                : "\(hit.path):\(n ?? 1)"
            rows.append(Row(id, hit.text?.trimmingCharacters(in: .whitespaces) ?? file, detail, "doc.text"))
        }
        // Conversation results are slower. Append them so Return always opens the same file.
        if page == .open && location.1 == nil {
            for item in history.prefix(5) where seen.insert(.conversation(item)).inserted {
                rows.append(
                    Row(
                        .conversation(item), item.title, item.provider + " · " + item.cwd,
                        "bubble.left.and.text.bubble.right"))
            }
        }
        return rows
    }

    private var prompt: LocalizedStringKey {
        switch page {
        case .grep: "Search code"
        case .open: "Search files, tabs and conversations"
        case .actions: "Search commands"
        default: "Type to search"
        }
    }

    private func hit(_ row: Row, selected: Bool) -> some View {
        Button {
            panel.visit(row.id)
        } label: {
            HStack(spacing: 12) {
                Group {
                    if let path = row.path {
                        ReviewFileIcon.file((path as NSString).lastPathComponent)
                    } else {
                        Image(systemName: row.icon).foregroundStyle(WorkspaceTheme.accent)
                    }
                }.frame(width: 23)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.title).lineLimit(1).truncationMode(page == .grep ? .tail : .middle)
                        .fontWeight(selected ? .semibold : .regular)
                    if !row.detail.isEmpty {
                        Text(verbatim: row.detail).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(row.icon == "terminal" ? .middle : .head)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "return").font(.caption.weight(.medium)).foregroundStyle(WorkspaceTheme.accent)
                }
            }.padding(.horizontal, 11).frame(minHeight: row.detail.isEmpty ? 42 : 49)
                .background(WorkspaceTheme.accent.opacity(selected ? 0.17 : 0), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(WorkbenchRowStyle())
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help([row.title, row.detail].filter { !$0.isEmpty }.joined(separator: " · "))
            .contextMenu {
                if let path = row.path {
                    Button("Copy Path", systemImage: "doc.on.doc") { TerminalSession.copyText(path) }
                    if let project = sourceProject(row)?.active.project {
                        Button("Copy Absolute Path", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                            TerminalSession.copyText(project.absolutePath(for: path))
                        }
                    }
                }
            }
    }

    private func sourceProject(_ row: Row) -> WorkspaceProject? {
        if case .document(let id, _) = row.id { return desk.projects.first { $0.id == id } }
        return desk.current
    }

    // TextField can keep the handler from the beginning of an editing session.
    // Resolve the current query and stable selection only when Return is pressed.
    private func submit() {
        let rows = results
        pendingSubmit = nil
        if let target = rows.first(where: { $0.id == selection }) ?? rows.first {
            panel.visit(target.id)
        } else if page == .open || page == .grep, !search.query.isEmpty, desk.current != nil, loaded != request {
            // Return may precede the debounced remote search. Only this exact
            // query, project and connection may complete the navigation.
            pendingSubmit = request
        }
    }

    var body: some View {
        let rows = results
        let selected = rows.firstIndex(where: { $0.id == selection }) ?? 0
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(prompt, text: $filter.query)
                    .focused($searching)
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    .submitLabel(.go)
                    .onSubmit(submit)
                    .onKeyPress(.upArrow) {
                        guard !rows.isEmpty else { return .ignored }
                        selection = rows[(selected + rows.count - 1) % rows.count].id
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard !rows.isEmpty else { return .ignored }
                        selection = rows[(selected + 1) % rows.count].id
                        return .handled
                    }
                if loading { ProgressView().controlSize(.small) }
                if !filter.query.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") {
                        filter.query = ""
                        searching = true
                    }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                if page == .open || page == .grep {
                    Menu {
                        Toggle("Include Ignored Files", isOn: $filter.ignored)
                        if page == .grep { Toggle("Match Case", isOn: $filter.sensitive) }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(
                                filter.ignored || filter.sensitive ? WorkspaceTheme.accent : WorkspaceTheme.secondary
                            )
                            .frame(minWidth: 26, minHeight: 26)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .fixedSize().accessibilityLabel("Search Options").help("Search Options")
                }
            }.buttonStyle(.plain).workbenchField(focused: searching)
                .padding(.horizontal, 16).padding(.bottom, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if !loading && rows.isEmpty {
                            ContentUnavailableView(
                                page == .grep && filter.query.isEmpty ? "Search code" : "No matches",
                                systemImage: page.icon)
                        }
                        ForEach(rows) { row in
                            hit(row, selected: rows.indices.contains(selected) && rows[selected].id == row.id)
                        }
                        if loaded == request && response.limited {
                            Text("Showing top matches. Refine your search.").font(.caption).padding(10)
                        }
                    }.padding(.horizontal, 10).padding(.bottom, 10)
                }.scrollDismissesKeyboard(.interactively)
                    .onChange(of: selection) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .onChange(of: request) { _, _ in
                        if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
            }
            if page == .open || !rows.isEmpty {
                HStack(spacing: 10) {
                    if page == .open {
                        Label("Add :line to jump to a line", systemImage: "number")
                    }
                    Spacer(minLength: 0)
                    #if os(macOS)
                        Label("Navigate", systemImage: "arrow.up.arrow.down")
                        Label("Open", systemImage: "return")
                    #endif
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18)
                    .frame(minHeight: 32).background(.white.opacity(0.025))
            }
        }
        .onAppear { searching = true }
        .task(id: request) {
            let current = request
            if pendingSubmit != current { pendingSubmit = nil }
            selection = nil
            loaded = nil
            loading = false
            response = .init()
            history = []
            let query = current.search
            guard page == .open || page == .grep, !query.query.isEmpty, let remote = desk.current?.active.remote else {
                return
            }
            do {
                loading = true
                panel.tools.error = nil
                try await Task.sleep(for: .milliseconds(160))
                let answer = try await remote.tool(
                    page == .grep ? "grep" : "quick", query, as: FileSearch.Response.self)
                guard !Task.isCancelled, request == current else { return }
                loaded = current
                response = answer
                if pendingSubmit == current {
                    pendingSubmit = nil
                    if let hit = answer.items.first, panel.tools.presented, panel.tools.page == page {
                        loading = false
                        panel.visit(.location(hit.path, hit.line ?? current.line))
                        return
                    }
                }
                if page == .open, location.1 == nil {
                    let hits = try? await remote.tool("history", ["query": query.query], as: AgentHistory.self)
                    if !Task.isCancelled { history = hits?.items ?? [] }
                }
            } catch { if !Task.isCancelled { panel.tools.error = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
    }
    private struct Request: Equatable {
        let search: FileSearch
        let line: Int?
        let root: UUID?
        let client: String?
    }
}
