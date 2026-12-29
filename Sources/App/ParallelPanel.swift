import SwiftUI

struct Experiment: Decodable, Identifiable, Sendable {
    let path, name, branch, head, base: String
    let changed, committed: Int
    let merged: Bool
    let agent, phase, agentOutput, output, error: String?
    let elapsed, started, testMs: UInt64?
    let testPassed: Bool?
    var id: String { path }
    var busy: Bool { phase == "running" || phase == "testing" }
    var status: String {
        switch phase {
        case "error": String(localized: "Failed")
        case "running": String(localized: "Working")
        case "testing": String(localized: "Testing")
        case "stopped": String(localized: "Stopped")
        case "done": String(localized: "Completed")
        default: String(localized: "Ready")
        }
    }
    struct Plan: Encodable {
        let base: String
        let items: [Spec]
    }
    struct Spec: Identifiable, Encodable {
        var id = UUID()
        var name: String
        var agent: String
        var prompt = ""
        var tests = ""
    }
}

struct ParallelPanel: View {
    let panel: WorkbenchPanel
    @State private var runs = [Experiment]()
    @State private var summary: RepositorySummary?
    @State private var base = "HEAD"
    @State private var creating = false
    @State private var items: [Experiment.Spec] = [
        .init(name: "option-a", agent: "codex"), .init(name: "option-b", agent: "claude"),
    ]
    @State private var shared = true
    @State private var prompt = ""
    @State private var tests = ""
    @State private var commit = ""
    @State private var request = [String: String]()
    @State private var busy = false
    @State private var compare = Set<String>()
    @State private var diffs = [String: CombinedReview]()
    @State private var grouped = false

    private var remote: ReviewRemote? { panel.desk.current?.active.remote }
    private var canStart: Bool {
        !items.isEmpty && Set(items.map(\.name)).count == items.count
            && items.allSatisfy { !$0.name.isEmpty && ($0.agent.isEmpty || !(shared ? prompt : $0.prompt).isEmpty) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if creating {
                    Button("Back", systemImage: "chevron.left") { creating = false }
                    Spacer()
                    Button("Create & Start", systemImage: "play.fill") { request = ["action": "create"] }
                        .buttonStyle(.borderedProminent).disabled(!canStart)
                } else {
                    Picker("View", selection: $grouped) {
                        Text("Worktrees").tag(false)
                        Text("Projects").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    if !grouped {
                        Button("Refresh", systemImage: "arrow.clockwise") { load() }.labelStyle(.iconOnly)
                        Button("New", systemImage: "plus") { creating = true }.disabled(summary == nil)
                    }
                }
            }.padding(.horizontal, 16).frame(minHeight: 54)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if grouped {
                        ForEach(panel.desk.projects) { project in
                            ProjectChanges(panel: panel, project: project)
                        }
                    } else if creating {
                        form
                    } else {
                        if runs.isEmpty && summary != nil {
                            ContentUnavailableView(
                                "No Worktrees", systemImage: "square.stack.3d.up",
                                description: Text("Create an isolated branch for each approach."))
                        }
                        ForEach(runs) { row in card(row) }
                        if !compare.isEmpty { comparison }
                    }
                }.padding(16)
            }.id(creating)
        }.buttonStyle(.bordered).disabled(busy)
            .task(id: remote?.root) {
                guard let remote else { return }
                await refresh(remote)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    if !busy && !Task.isCancelled && runs.contains(where: \.busy) {
                        await refresh(remote, runsOnly: true)
                    }
                }
            }
            .confirmationDialog(
                "Confirm Worktree Action",
                isPresented: Binding(get: { !request.isEmpty }, set: { if !$0 { request = [:] } }),
                titleVisibility: .visible, presenting: request
            ) { op in
                if op["action"] == "remove" {
                    Button("Remove Merged Worktree & Branch", role: .destructive) { act(op) }
                } else {
                    Button("Continue") { act(op) }
                }
            } message: { op in
                if op["action"] == "create" {
                    Text(
                        "Each selected CLI receives the prompt in a separate checkout on the server. Test commands run in its shell after success."
                    )
                } else if op["action"] == "merge" {
                    Text("Fast-forward \(op["branch"] ?? "") to erhu/\(op["name"] ?? "").")
                } else if op["action"] == "commit" {
                    Text("Stage and commit all reviewed files in erhu/\(op["name"] ?? "").")
                } else {
                    Text(verbatim: (op["name"] ?? "") + "\n" + (op["tests"] ?? ""))
                }
            }
    }

    @ViewBuilder private var form: some View {
        Picker("Base Branch", selection: $base) {
            Text("HEAD").tag("HEAD")
            ForEach(summary?.branches ?? [], id: \.self) { Text($0).tag($0) }
            ForEach(summary?.commits.prefix(12).map({ $0 }) ?? []) {
                Text(String($0.id.prefix(7)) + " · " + $0.title).tag($0.id)
            }
        }
        Toggle("Use the same prompt", isOn: $shared).toggleStyle(.switch)
        if shared {
            TextField("Prompt", text: $prompt, axis: .vertical).lineLimit(3...8).textFieldStyle(.roundedBorder)
        }
        ForEach($items) { $spec in
            VStack {
                HStack {
                    TextField("Branch suffix", text: $spec.name).textFieldStyle(.roundedBorder)
                    Picker("Agent", selection: $spec.agent) {
                        Text("Codex").tag("codex")
                        Text("Claude Code").tag("claude")
                        Text("No Agent").tag("")
                    }.labelsHidden().fixedSize()
                    Button("Delete", systemImage: "minus.circle") { items.removeAll { $0.id == spec.id } }
                        .labelStyle(.iconOnly).disabled(items.count == 1)
                }
                if !shared && !spec.agent.isEmpty {
                    TextField("Prompt", text: $spec.prompt, axis: .vertical).lineLimit(2...8).textFieldStyle(
                        .roundedBorder)
                }
            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
        Button("Add Worktree", systemImage: "plus") {
            items.append(.init(name: "option-\(items.count+1)", agent: "codex"))
        }
        .disabled(items.count >= 4)
        TextField("Test command after success (optional)", text: $tests, axis: .vertical).textFieldStyle(.roundedBorder)
            .font(.body.monospaced())
    }

    private func card(_ row: Experiment) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Button {
                    toggle(row)
                } label: {
                    Label("Compare", systemImage: compare.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .font(.callout).frame(minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(
                    compare.contains(row.id) ? WorkspaceTheme.accent : Color.secondary)
                Text(verbatim: row.branch).font(.headline).lineLimit(1)
                Spacer()
                Text(row.status).foregroundStyle(row.phase == "error" ? .orange : WorkspaceTheme.accent)
                Menu {
                    if row.busy {
                        Button("Stop Task", role: .destructive) { request = command("cancel", row) }
                    } else {
                        Button("Run Tests") { request = command("test", row).merging(["tests": tests]) { _, v in v } }
                            .disabled(tests.isEmpty)
                        Button("Fast-Forward Merge") {
                            guard let summary, let ref = summary.expectedRef else { return }
                            request = command("merge", row).merging([
                                "destination": summary.head, "expectedRef": ref, "branch": summary.branch
                            ]) { _, v in v }
                        }.disabled(
                            summary?.expectedRef == nil || row.merged || row.changed != 0 || row.phase == "error"
                                || panel.desk.current?.uncommitted == true)
                        Button("Remove Merged Worktree & Branch", role: .destructive) {
                            request = command("remove", row)
                        }
                        .disabled(!row.merged || row.changed != 0)
                    }
                    Button("Copy Path") { TerminalSession.copyText(row.path) }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 28, height: 32)
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            HStack {
                if let agent = row.agent { Text(verbatim: agent.capitalized) }
                Text("Changed files · \(row.changed)")
                Text("Committed · \(row.committed)")
                Spacer()
                if let elapsed = row.elapsed { Text("\(elapsed) ms").monospacedDigit() }
                if let ms = row.testMs {
                    Label("\(ms) ms", systemImage: row.testPassed == true ? "checkmark.circle" : "xmark.circle")
                        .foregroundStyle(row.testPassed == true ? .green : .orange)
                }
            }.font(.caption).foregroundStyle(.secondary)
            if let error = row.error { Text(error).font(.caption).foregroundStyle(.orange) }
            let logs = [row.agentOutput, row.output != row.agentOutput ? row.output : nil].compactMap { $0 }.joined(
                separator: "\n")
            if !logs.isEmpty {
                DisclosureGroup("Output") {
                    Text(verbatim: logs).font(.caption.monospaced()).textSelection(.enabled).frame(
                        maxWidth: .infinity, alignment: .leading)
                }
            }
        }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var comparison: some View {
        Divider()
        HStack {
            TextField("Test command", text: $tests).textFieldStyle(.roundedBorder).font(.body.monospaced())
            Button("Compare Changes") { compareSelected() }
        }
        if !diffs.isEmpty {
            TextField("Commit message", text: $commit).textFieldStyle(.roundedBorder)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(runs.filter { compare.contains($0.id) }) { row in
                        if let review = diffs[row.id], let source = remote {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(verbatim: row.name).bold()
                                    Spacer()
                                    Button("Commit All") {
                                        request = command("commit", row).merging(["message": commit, "tree": review.to])
                                        { _, v in v }
                                    }.disabled(commit.isEmpty || row.busy || row.changed == 0)
                                }
                                ForEach(review.files) { file in
                                    ReviewPatchRow(
                                        file: file, review: review, remote: source, readOnly: true, undo: .constant(nil)
                                    )
                                }
                            }.frame(width: compare.count > 1 ? 318 : 440)
                        }
                    }
                }
            }
        }
    }
    private func toggle(_ row: Experiment) {
        if !compare.insert(row.id).inserted {
            compare.remove(row.id)
            diffs[row.id] = nil
        }
    }
    private func command(_ op: String, _ row: Experiment) -> [String: String] {
        ["action": op, "name": row.name, "head": row.head]
    }
    private func compareSelected() {
        perform { remote in
            for row in runs where compare.contains(row.id) {
                diffs[row.id] = try await remote.tool("runDiff", ["name": row.name], as: CombinedReview.self)
            }
        }
    }
    private func load() { perform { remote in await refresh(remote) } }
    private func refresh(_ remote: ReviewRemote, runsOnly: Bool = false) async {
        do {
            if !runsOnly { summary = try await remote.tool("gitSummary", as: RepositorySummary.self) }
            runs = try await remote.tool("worktrees", as: [Experiment].self)
            compare.formIntersection(Set(runs.map(\.id)))
        } catch { if !Task.isCancelled { panel.tools.error = error.localizedDescription } }
    }
    private func perform(_ operation: @escaping @MainActor (ReviewRemote) async throws -> Void) {
        guard let remote else { return }
        busy = true
        panel.tools.error = nil
        Task {
            defer { busy = false }
            do { try await operation(remote) } catch { panel.tools.error = error.localizedDescription }
            await refresh(remote)
        }
    }
    private func act(_ op: [String: String]) {
        perform { remote in
            if op["action"] == "create" {
                let plan = Experiment.Plan(
                    base: base,
                    items: items.map { item in
                        var spec = item
                        if shared { spec.prompt = prompt }
                        spec.tests = tests
                        return spec
                    })
                _ = try await remote.tool("createWorktrees", plan, as: WorkbenchResult.self)
                creating = false
            } else {
                _ = try await remote.tool("runAction", op, as: WorkbenchResult.self)
                if op["action"] == "merge" { await panel.desk.current?.active.refresh(reset: true) }
            }
            diffs = [:]
        }
    }
}

private struct ProjectChanges: View {
    let panel: WorkbenchPanel
    let project: WorkspaceProject
    @State private var summary: RepositorySummary?
    @State private var failure: String?
    var body: some View {
        DisclosureGroup {
            if let summary {
                ForEach(summary.changes) { change in
                    Button {
                        panel.visit(.document(project.id, ReviewTab(change.path)))
                    } label: {
                        HStack {
                            Text(verbatim: change.status).monospaced().foregroundStyle(.orange)
                            Text(verbatim: change.path).lineLimit(1).truncationMode(.middle)
                            Spacer()
                        }.contentShape(Rectangle()).padding(.vertical, 5)
                    }.buttonStyle(.plain)
                }
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.orange) }
        } label: {
            HStack {
                Label(project.sourceName, systemImage: "folder")
                Spacer()
                if let summary { Text("\(summary.branch) · \(summary.changes.count)").foregroundStyle(.secondary) }
            }
        }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .task {
                do { summary = try await project.active.remote.tool("gitSummary", as: RepositorySummary.self) } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
    }
}
