import SwiftUI

struct ShellBlock: Decodable, Sendable, Equatable {
    let command, output: String
    let error, cwd: String?
    let duration, ended: UInt64?
    let exitCode: Int?
    var failed: Bool { (exitCode ?? 0) != 0 || error != nil }
    static func canRun(in row: TerminalTask) -> Bool {
        guard let process = row.process?.lowercased(), row.single == true, row.cwd != nil,
            row.activity == nil
        else { return false }
        return ["bash", "zsh", "sh", "ksh", "dash", "fish", "nu", "tcsh", "csh"].contains(process)
    }
    func canRepeat(in row: TerminalTask) -> Bool {
        guard ended != nil, let cwd, cwd.hasPrefix("/"), cwd.utf8.elementsEqual((row.cwd ?? "").utf8) else {
            return false
        }
        return Self.canRun(in: row) && !command.isEmpty && VoiceInput.clean(command) == command
    }
    var problem: String { error?.isEmpty == false ? error! : output }
}

struct CommandHistoryPanel: View {
    let panel: WorkbenchPanel
    @State private var row: TerminalTask?
    @State private var refresh = 0
    @State private var pending: ShellBlock?
    @State private var target: VoiceTarget?
    @State private var onlyErrors = false
    @State private var query = ""
    private var session: TerminalSession { panel.session }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                WorkbenchFilter(prompt: "Filter commands", text: $query)
                Toggle("Failures", isOn: $onlyErrors).toggleStyle(.button)
                Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }.labelStyle(.iconOnly)
                    .buttonStyle(WorkbenchIconStyle()).help("Refresh")
            }.frame(minHeight: 44).padding(.horizontal, 16)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let row {
                        let entries = (row.blocks ?? []).filter {
                            (!onlyErrors || $0.failed) && FileSearch.matches(query, $0.command)
                        }
                        if entries.isEmpty && !(row.blocks ?? []).isEmpty {
                            ContentUnavailableView("No matching commands", systemImage: "terminal")
                        } else if entries.isEmpty {
                            Text(
                                "No matching commands. Shell integration with OSC 133 or 633 is required for command boundaries."
                            )
                            .font(.callout).foregroundStyle(.secondary)
                            if let text = row.output, !text.isEmpty {
                                Text("Current Screen").font(.headline)
                                Text(verbatim: text).font(.caption.monospaced()).textSelection(.enabled)
                                Button("Copy Output") { TerminalSession.copyText(text) }
                            }
                        }
                        ForEach(Array(entries.enumerated()), id: \.offset) { _, block in
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 8) {
                                    if let cwd = block.cwd {
                                        Label(cwd, systemImage: "folder").font(.caption).foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                    if !block.canRepeat(in: row) {
                                        Text(
                                            "Run again requires the original directory and an idle shell. You can still copy the command."
                                        )
                                        .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: block.output).font(.callout.monospaced()).textSelection(.enabled)
                                    if let error = block.error { Text(verbatim: error).foregroundStyle(.orange) }
                                    HStack {
                                        Menu("Copy", systemImage: "doc.on.doc") {
                                            Button("Copy Command") { TerminalSession.copyText(block.command) }.disabled(
                                                block.command.isEmpty)
                                            Button("Copy Output") { TerminalSession.copyText(block.output) }
                                            if block.failed {
                                                Button("Copy Error") { TerminalSession.copyText(block.problem) }
                                            }
                                        }.fixedSize()
                                        Button("Add to Feedback", systemImage: "text.bubble") {
                                            panel.tools.finish {
                                                panel.desk.feedback.add(
                                                    "$ " + block.command + "\n" + block.output, to: target)
                                            }
                                        }
                                        Spacer()
                                        Button("Run Again", systemImage: "arrow.clockwise") { pending = block }
                                            .disabled(!block.canRepeat(in: row) || session.voiceTarget != target)
                                    }.workbenchActions()
                                }.padding(.vertical, 8)
                            } label: {
                                HStack {
                                    Image(systemName: block.failed ? "xmark.circle" : "terminal").foregroundStyle(
                                        block.failed ? .orange : WorkspaceTheme.accent)
                                    Text(verbatim: block.command.isEmpty ? "—" : block.command).monospaced().lineLimit(
                                        2)
                                    Spacer()
                                    if let code = block.exitCode {
                                        Text("Exit \(code)").font(.caption.monospacedDigit())
                                            .foregroundStyle(block.failed ? .orange : WorkspaceTheme.secondary)
                                    }
                                    if let ms = block.duration { Text("\(ms) ms").foregroundStyle(.secondary) }
                                }.frame(minHeight: 34)
                            }.padding(10).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                        }
                    } else if panel.tools.error == nil {
                        ProgressView()
                    }
                }.padding(16)
            }
        }
        .task(id: refresh) {
            guard let remote = session.reviewRemote, let current = session.voiceTarget else {
                panel.tools.error = String(localized: "Task no longer available")
                return
            }
            target = current
            panel.tools.error = nil
            do {
                let all = try await remote.tool("tasks", as: [TerminalTask].self)
                guard let item = all.first(where: { $0.session == current.session && $0.tab == current.tab }) else {
                    throw ErhuError.server(String(localized: "Task no longer available"))
                }
                row = try await remote.tool("commandBlocks", item.address, as: TerminalTask.self)
            } catch { if !Task.isCancelled { panel.tools.error = error.localizedDescription } }
        }
        .confirmationDialog(
            "Run Again?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible, presenting: pending
        ) { block in
            Button("Run Again") {
                guard let row, let target, session.voiceTarget == target else { return }
                Task {
                    guard
                        let now = try? await session.reviewRemote?.tool(
                            "taskDetail", row.address, as: TerminalTask.self),
                        now.pane == row.pane, now.single == true, now.cwd == row.cwd, now.process == row.process,
                        block.canRepeat(in: now), session.voiceTarget == target
                    else {
                        panel.tools.error = String(
                            localized: "Target changed. Check the terminal before running again.")
                        return
                    }
                    guard let input = TaskInput(now, text: block.command, bracketed: false, command: block) else {
                        return
                    }
                    session.sendTaskInput(input, to: target) { ok in
                        if ok {
                            panel.tools.presented = false
                        } else {
                            panel.tools.error = String(
                                localized: "Command not confirmed. Check the terminal before retrying.")
                        }
                    }
                }
            }
        } message: { block in
            Text(verbatim: [block.cwd, block.command].compactMap { $0 }.joined(separator: "\n"))
        }
    }
}
