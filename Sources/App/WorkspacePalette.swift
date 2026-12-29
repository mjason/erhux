import SwiftUI

struct WorkspacePalette: View {
    let panel: WorkbenchPanel
    let page: WorkbenchPage
    @State private var filter = FileSearch()
    @State private var response = FileSearch.Response()
    @State private var selected = 0
    @State private var history: [AgentHistory.Record] = []
    @State private var loading = false
    @FocusState private var searching: Bool
    private var desk: WorkspaceDesk { panel.desk }
    private var location: (String, Int?) { page == .open ? FileSearch.location(filter.query) : (filter.query, nil) }
    private var search: FileSearch {
        FileSearch(query: location.0, ignored: filter.ignored, sensitive: filter.sensitive)
    }
    private struct Row: Identifiable {
        let id: WorkbenchTarget
        let title: String
        let detail: String
        let icon: String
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
                rows.append(
                    Row(
                        .terminal(status.session, status.version.epoch, tab.id), status.tabTitle(at: i),
                        tab.cwd ?? status.session, "terminal"))
            }
        }
        for project in desk.projects {
            rows.append(Row(.project(project.id), project.sourceName, project.active.remote.root, "folder"))
            for group in project.all {
                for tab in group.tabs {
                    rows.append(
                        Row(
                            .document(project.id, tab), tab.name, project.sourceName + "  /  " + tab.path,
                            tab.port > 0 ? "globe" : "doc"))
                }
            }
        }
        let order = panel.tools.recent
        if page == .recent {
            for case .document(let id, let tab) in order where !rows.contains(where: { $0.id == .document(id, tab) }) {
                if let p = desk.projects.first(where: { $0.id == id }) {
                    rows.append(Row(.document(id, tab), tab.name, p.sourceName + "  /  " + tab.path, "clock"))
                }
            }
            return order.compactMap { key in rows.first { $0.id == key } }
        }
        return rows.sorted { (order.firstIndex(of: $0.id) ?? Int.max) < (order.firstIndex(of: $1.id) ?? Int.max) }
    }
    private var results: [Row] {
        var rows =
            page == .grep || location.1 != nil
            ? [] : localRows.filter { FileSearch.matches(filter.query, $0.title + " " + $0.detail) }
        if page == .open {
            rows += history.prefix(5).map {
                Row(.conversation($0), $0.title, $0.provider + " · " + $0.cwd, "bubble.left.and.text.bubble.right")
            }
        }
        let opened = Set(rows.map(\.id))
        for hit in response.items {
            if let p = desk.current, hit.line == nil, opened.contains(.document(p.id, ReviewTab(hit.path))) { continue }
            let n = hit.line ?? location.1
            let file = (hit.path as NSString).lastPathComponent + (n.map { ":\($0)" } ?? "")
            rows.append(
                Row(
                    .location(hit.path, n), hit.text ?? file, hit.text == nil ? hit.path : hit.path + "   \(n ?? 1)",
                    "doc.text"))
        }
        return rows
    }
    var body: some View {
        let rows = results
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: page.icon).foregroundStyle(WorkspaceTheme.accent)
                TextField(page == .grep ? "Search code" : "Type to search", text: $filter.query)
                    .textFieldStyle(.plain).font(.title3).focused($searching)
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { if rows.indices.contains(selected) { panel.visit(rows[selected].id) } }
                    .onKeyPress(.upArrow) {
                        selected = max(0, selected - 1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        selected = min(max(0, rows.count - 1), selected + 1)
                        return .handled
                    }
                if loading { ProgressView().controlSize(.small) }
                if !filter.query.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") { filter.query = "" }.labelStyle(.iconOnly)
                }
                if page == .open || page == .grep {
                    Menu {
                        Toggle("Include Ignored Files", isOn: $filter.ignored)
                        if page == .grep { Toggle("Match Case", isOn: $filter.sensitive) }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Search Options")
                }
            }.buttonStyle(.plain).padding(.horizontal, 18).frame(height: 55)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        if page == .open && filter.query.isEmpty {
                            HStack(spacing: 8) {
                                ForEach([WorkbenchPage.recent, .grep, .actions]) { tab in
                                    Button(tab.name, systemImage: tab.icon) { panel.tools.show(tab) }
                                        .labelStyle(.titleAndIcon).lineLimit(1).minimumScaleFactor(0.75)
                                }
                                Spacer(minLength: 0)
                            }.padding(8).buttonStyle(.bordered)
                        }
                        if !loading && rows.isEmpty {
                            ContentUnavailableView(
                                page == .grep && filter.query.isEmpty ? "Search code" : "No matches",
                                systemImage: page.icon)
                        }
                        ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                            Button {
                                panel.visit(row.id)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: row.icon).foregroundStyle(WorkspaceTheme.accent).frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: row.title).lineLimit(1).truncationMode(.middle)
                                        if !row.detail.isEmpty {
                                            Text(verbatim: row.detail).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1).truncationMode(.head)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    if i == selected { Image(systemName: "return").foregroundStyle(.secondary) }
                                }.padding(.horizontal, 11).frame(minHeight: 48)
                                    .background(
                                        i == selected ? WorkspaceTheme.accent.opacity(0.18) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9)
                                    )
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(i)
                        }
                        if response.limited {
                            Text("Showing top matches. Refine your search.").font(.caption).padding(10)
                        }
                    }.padding(8)
                }.onChange(of: selected) { _, index in proxy.scrollTo(index) }
            }
        }
        .onAppear { searching = true }
        .task(id: Request(search: search, root: desk.current?.id, client: desk.current?.active.remote.client)) {
            selected = 0
            loading = false
            response = .init()
            history = []
            panel.tools.error = nil
            let query = search
            guard page == .open || page == .grep, !query.query.isEmpty, let remote = desk.current?.active.remote else {
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(160))
                loading = true
                let answer = try await remote.tool(
                    page == .grep ? "grep" : "quick", query, as: FileSearch.Response.self)
                guard !Task.isCancelled else { return }
                response = answer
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
        let root: UUID?
        let client: String?
    }
}
