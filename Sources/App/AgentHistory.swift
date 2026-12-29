import SwiftUI

struct AgentHistory: Decodable, Sendable {
    struct Record: Codable, Sendable, Identifiable, Hashable {
        var id, provider, cwd, title: String
        var modified: UInt64
        var messages: [Message]?
        var truncated: Bool?
        var key: String { provider + "/" + id }
    }
    struct Message: Codable, Sendable, Hashable {
        var role, text: String
    }
    var items: [Record] = []
    var limited: Bool = false
}

struct AgentHistoryPanel: View {
    let panel: WorkbenchPanel
    @State private var query = ""
    @State private var favorites = false
    @State private var selection: AgentHistory.Record?
    @State private var history = AgentHistory()
    @State private var loading = false
    @State private var restoring = false
    @State private var confirm = false
    @AppStorage("erhu.conversationStars") private var stars = Data()
    var saved: Set<String> { (try? JSONDecoder().decode(Set<String>.self, from: stars)) ?? [] }
    private func key(_ row: AgentHistory.Record) -> String { panel.serverID.uuidString + "/" + row.key }
    private var remote: ReviewRemote? { panel.desk.current?.active.remote }
    private var results: [AgentHistory.Record] {
        let pinned = saved
        return history.items.filter { !favorites || pinned.contains(key($0)) }.sorted {
            pinned.contains(key($0)) && !pinned.contains(key($1))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let row = selection {
                    Button("Back", systemImage: "chevron.left") { selection = nil }.labelStyle(.iconOnly)
                    Text(row.provider).bold()
                    Text(row.cwd).font(.caption).foregroundStyle(.secondary).truncationMode(.head).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Resume", systemImage: "play.fill") { confirm = true }.disabled(restoring)
                } else {
                    WorkbenchFilter(prompt: "Search conversations in this project", text: $query)
                    Button("Starred", systemImage: favorites ? "star.fill" : "star") { favorites.toggle() }.labelStyle(
                        .iconOnly
                    )
                    .buttonStyle(WorkbenchIconStyle()).help("Starred").accessibilityAddTraits(
                        favorites ? .isSelected : [])
                }
                if loading || restoring { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 16).frame(minHeight: 44).workbenchActions()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let row = selection {
                        if row.truncated == true {
                            Text("Showing excerpts from this conversation.").foregroundStyle(.secondary)
                        }
                        ForEach(Array((row.messages ?? []).enumerated()), id: \.offset) { _, message in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(message.role == "user" ? String(localized: "You") : row.provider).font(
                                        .headline)
                                    Spacer()
                                    Button("Copy", systemImage: "doc.on.doc") { TerminalSession.copyText(message.text) }
                                        .labelStyle(.iconOnly).help("Copy")
                                    Button("Add to Follow-up Queue", systemImage: "text.badge.plus") {
                                        if let target = panel.session.voiceTarget {
                                            panel.session.followUps.append(message.text, to: target)
                                            panel.tools.show(.drafts)
                                        }
                                    }.labelStyle(.iconOnly).help("Add to Follow-up Queue").disabled(
                                        panel.session.voiceTarget == nil)
                                }.buttonStyle(WorkbenchIconStyle())
                                Text(verbatim: message.text).textSelection(.enabled).frame(
                                    maxWidth: .infinity, alignment: .leading)
                            }.padding(14).background(
                                message.role == "user" ? WorkspaceTheme.accent.opacity(0.1) : .white.opacity(0.045),
                                in: RoundedRectangle(cornerRadius: 12))
                        }
                    } else {
                        if results.isEmpty && !loading {
                            ContentUnavailableView("No matches", systemImage: "bubble.left.and.text.bubble.right")
                        }
                        ForEach(results, id: \.key) { row in
                            HStack {
                                Button {
                                    selection = row
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(verbatim: row.title).lineLimit(2).multilineTextAlignment(.leading)
                                        HStack {
                                            Text(row.provider).foregroundStyle(WorkspaceTheme.accent)
                                            Text(row.cwd).lineLimit(1).truncationMode(.head)
                                            Spacer(minLength: 6)
                                            Text(Date(timeIntervalSince1970: Double(row.modified)), style: .relative)
                                        }.font(.caption).foregroundStyle(.secondary)
                                    }.padding(.horizontal, 9).frame(minHeight: 52).contentShape(Rectangle())
                                }.buttonStyle(WorkbenchRowStyle())
                                Button("Starred", systemImage: saved.contains(key(row)) ? "star.fill" : "star") {
                                    var set = saved
                                    if !set.insert(key(row)).inserted { set.remove(key(row)) }
                                    stars = (try? JSONEncoder().encode(set)) ?? Data()
                                }.labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle()).help("Starred")
                            }
                        }
                        if history.limited {
                            Text("Showing top matches. Refine your search.").foregroundStyle(.secondary)
                        }
                    }
                }.padding(16)
            }.id(selection?.key)
        }
        .onAppear {
            selection = panel.tools.historyItem
            panel.tools.historyItem = nil
        }
        .task(id: [query, remote?.root ?? "", selection?.key ?? ""]) {
            guard let remote else { return }
            loading = true
            panel.tools.error = nil
            do {
                if let row = selection {
                    let full = try await remote.tool(
                        "conversation", ["provider": row.provider, "id": row.id], as: AgentHistory.Record.self)
                    if !Task.isCancelled { selection = full }
                } else {
                    try await Task.sleep(for: .milliseconds(220))
                    let list = try await remote.tool("history", ["query": query], as: AgentHistory.self)
                    if !Task.isCancelled { history = list }
                }
            } catch { if !Task.isCancelled { panel.tools.error = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
        .confirmationDialog("Resume in a New Terminal Tab?", isPresented: $confirm, presenting: selection) { row in
            Button("Resume") {
                guard let remote, let target = panel.session.voiceTarget else { return }
                restoring = true
                Task {
                    defer { restoring = false }
                    do {
                        let reply = try await remote.tool(
                            "resume", ["provider": row.provider, "id": row.id, "session": target.session],
                            as: WorkbenchResult.self)
                        panel.tools.finish {
                            guard let status = panel.session.nativeStatus, status.session == target.session,
                                status.version.epoch == target.epoch, let tab = UInt64(reply.message),
                                status.tabs.contains(where: { $0.id == tab })
                            else { return }
                            panel.desk.terminal()
                            panel.session.selectTab(tab, epoch: status.version.epoch)
                        }
                    } catch { panel.tools.error = error.localizedDescription }
                }
            }
        }
    }
}
