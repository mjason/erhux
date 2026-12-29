import SwiftTerm
import SwiftUI

@MainActor @Observable final class FollowUpQueue {
    struct Item: Identifiable, Equatable {
        var id = UUID()
        var text: String
        var target: VoiceTarget
    }
    private(set) var items: [Item] = []
    private(set) var armed: UUID?
    private(set) var sending: UUID?
    var note: String?
    @ObservationIgnored private var initial: TerminalTask?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var busy = false

    func append(_ text: String, to target: VoiceTarget) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        items.append(Item(text: text, target: target))
    }

    func edit(_ id: UUID, text: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        pause()
        items[i].text = text
    }

    func retarget(_ id: UUID, to target: VoiceTarget) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        pause()
        items[i].target = target
    }

    func remove(_ id: UUID) {
        pause()
        items.removeAll { $0.id == id }
    }
    func restore(_ item: Item, at index: Int) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        pause()
        items.insert(item, at: min(max(index, 0), items.count))
    }

    func move(_ source: Int, by delta: Int) {
        guard items.indices.contains(source), items.indices.contains(source + delta) else { return }
        pause()
        items.swapAt(source, source + delta)
    }
    func merge(_ index: Int) {
        guard items.indices.contains(index), items.indices.contains(index + 1),
            items[index].target == items[index + 1].target
        else { return }
        pause()
        let next = items.remove(at: index + 1)
        items[index].text += "\n" + next.text
    }

    func pause() {
        if armed != nil { note = String(localized: "Auto-send paused. Check the target and input.") }
        armed = nil
        initial = nil
        busy = false
        generation = UUID()
    }

    nonisolated static func agent(_ process: String?) -> Bool {
        guard let name = process?.lowercased() else { return false }
        return ["codex", "codex-code-mode", "claude", "claude-code"].contains(name)
    }
    nonisolated static func completed(_ original: TerminalTask, _ now: TerminalTask) -> Bool {
        original.generation != nil && original.generation == now.generation && original.started == now.started
            && original.address == now.address && original.pane == now.pane && original.cwd == now.cwd
            && original.program == now.program && original.process == now.process && agent(now.process)
            && original.single == true && now.single == true && original.activity?.app == now.activity?.app
            && original.activity?.state == .working && now.activity?.state == .done && now.updated > original.updated
    }

    func arm(in session: TerminalSession) async {
        pause()
        guard sending == nil, let first = items.first, let remote = session.reviewRemote,
            first.target == session.voiceTarget
        else {
            return
        }
        let token = generation
        do {
            let rows = try await remote.tool("tasks", as: [TerminalTask].self)
            guard token == generation else { return }
            guard let row = rows.first(where: { $0.session == first.target.session && $0.tab == first.target.tab }),
                row.single == true, row.activity?.state == .working, Self.agent(row.process),
                row.cwd != nil, row.generation != nil, first.target == session.voiceTarget
            else {
                note = String(localized: "Start a verified Codex or Claude task in a single pane first.")
                return
            }
            armed = first.id
            initial = row
            note = nil
            changed(in: session)
        } catch { if token == generation { note = error.localizedDescription } }
    }

    func changed(in session: TerminalSession) {
        guard let armed, let item = items.first, item.id == armed, let initial else { return }
        guard session.voiceTarget == item.target, let remote = session.reviewRemote,
            let tab = session.nativeStatus?.tabs.first(where: { $0.id == item.target.tab }),
            tab.processName == initial.process, tab.cwd == initial.cwd,
            tab.activity?.app == initial.activity?.app
        else {
            pause()
            return
        }
        if tab.activity?.state == .working {
            if busy { pause() }
            return
        }
        guard tab.activity?.state == .done else {
            pause()
            return
        }
        if busy { return }
        busy = true
        let token = generation
        Task {
            if !UserDefaults.standard.bool(forKey: TerminalSession.autoCheckpoint) {
                do { _ = try await remote.record(agent: initial.process, target: item.target) } catch {
                    guard token == self.generation else { return }
                    self.pause()
                    self.note = error.localizedDescription
                    return
                }
            }
            guard token == self.generation else { return }
            let current = try? await remote.tool("taskDetail", initial.address, as: TerminalTask.self)
            guard token == self.generation else { return }
            guard let current, Self.completed(initial, current),
                session.nativeStatus?.tabs.first(where: { $0.id == item.target.tab })?.activity?.state == .done
            else {
                self.pause()
                return
            }
            self.deliver(item, in: session, verified: current)
        }
    }

    func send(_ item: Item, in session: TerminalSession) {
        deliver(item, in: session, verified: nil)
    }

    // Keep the original while waiting on a checkpoint or server acknowledgement.
    // A late result must not delete a newer edit or another entry.
    func submit(_ item: Item, send: (@escaping ErhuConnection.Delivery) -> Void) {
        guard sending == nil, items.contains(item) else { return }
        sending = item.id
        note = nil
        send { [weak self] ok in
            guard let self, self.sending == item.id else { return }
            self.sending = nil
            if ok {
                self.items.removeAll { $0 == item }
            } else {
                self.note = String(
                    localized: "Delivery not confirmed. Your draft was kept. Check the terminal before retrying.")
            }
        }
    }

    private func deliver(_ item: Item, in session: TerminalSession, verified: TerminalTask?) {
        pause()
        guard items.contains(item), item.target == session.voiceTarget,
            let mode = session.terminal.terminalInputStateSnapshot()
        else { return }
        let text = VoiceInput.clean(item.text)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        submit(item) { reply in
            if let verified {
                guard let input = TaskInput(verified, text: text, bracketed: mode.bracketedPasteMode) else {
                    reply(false)
                    return
                }
                session.sendTaskInput(input, to: item.target, reply: reply)
            } else {
                var payload = mode.bracketedPasteMode ? EscapeSequences.bracketedPasteStart : []
                payload.append(contentsOf: text.utf8)
                if mode.bracketedPasteMode { payload.append(contentsOf: EscapeSequences.bracketedPasteEnd) }
                payload.append(13)
                session.sendDraft(payload, to: item.target, reply: reply)
            }
        }
    }
}

struct DraftQueuePanel: View {
    let panel: WorkbenchPanel
    @State private var manual: FollowUpQueue.Item?
    @Binding var draft: String
    private var queue: FollowUpQueue { panel.session.followUps }

    @State private var removed: (item: FollowUpQueue.Item, index: Int)?

    private func destination(_ item: FollowUpQueue.Item) -> String {
        let target = item.target
        guard let status = panel.session.keyboardTabStatus, status.session == target.session,
            status.version.epoch == target.epoch, target.connection == panel.session.connectionID,
            let i = status.tabs.firstIndex(where: { $0.id == target.tab })
        else {
            return target.session + (target.tab.map { " / \($0)" } ?? "")
        }
        return status.session + " / " + status.tabTitle(at: i)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if queue.sending != nil { ProgressView().controlSize(.small) }
                    if let note = queue.note { Text(note).foregroundStyle(.orange).font(.callout) }
                    if let first = queue.items.first {
                        Toggle(
                            "Send the first draft once when this task completes",
                            isOn: Binding(
                                get: { queue.armed != nil },
                                set: { on in
                                    if on {
                                        Task { await queue.arm(in: panel.session) }
                                    } else {
                                        queue.pause()
                                        queue.note = nil
                                    }
                                })
                        ).disabled(
                            first.target != panel.session.voiceTarget
                                || first.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                        .toggleStyle(.switch)
                    } else {
                        ContentUnavailableView(
                            "Nothing in your queue", systemImage: "text.badge.plus",
                            description: Text("Add text below to save it for this terminal tab."))
                    }
                    ForEach(Array(queue.items.enumerated()), id: \.element.id) { index, item in
                        let active = item.target == panel.session.voiceTarget
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(index + 1, format: .number).font(.caption.bold()).monospacedDigit()
                                    .foregroundStyle(WorkspaceTheme.accent).frame(width: 22, height: 22)
                                    .background(WorkspaceTheme.accent.opacity(0.12), in: Circle())
                                Text(verbatim: destination(item)).lineLimit(1).truncationMode(.middle)
                                    .help(destination(item))
                                Spacer(minLength: 0)
                                Button("Move Up", systemImage: "arrow.up") { queue.move(index, by: -1) }
                                    .disabled(index == 0).help("Move Up")
                                Button("Move Down", systemImage: "arrow.down") { queue.move(index, by: 1) }
                                    .disabled(index + 1 == queue.items.count).help("Move Down")
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    removed = (item, index)
                                    queue.remove(item.id)
                                }.help("Delete")
                            }.labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle())
                            if !active {
                                Button("Use Current Tab", systemImage: "arrow.turn.down.right") {
                                    if let target = panel.session.voiceTarget { queue.retarget(item.id, to: target) }
                                }.disabled(panel.session.voiceTarget == nil)
                            }
                            TextField(
                                "Draft",
                                text: Binding(
                                    get: {
                                        queue.items.first(where: { $0.id == item.id })?.text ?? ""
                                    }, set: { queue.edit(item.id, text: $0) }), axis: .vertical
                            )
                            .lineLimit(2...12).workbenchField()
                            HStack {
                                if index + 1 < queue.items.count && queue.items[index + 1].target == item.target {
                                    Button("Merge with Next") { queue.merge(index) }
                                }
                                Spacer()
                                Button("Copy", systemImage: "doc.on.doc") { TerminalSession.copyText(item.text) }
                                    .labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle()).help("Copy")
                                Button("Send Now", systemImage: "paperplane") { manual = item }
                                    .disabled(
                                        !active || item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    )
                                    .workbenchPrimary()
                            }
                        }.padding(12).background(.white.opacity(0.052), in: RoundedRectangle(cornerRadius: 12))
                    }
                }.padding(.horizontal, 16).padding(.bottom, 12)
            }.scrollDismissesKeyboard(.interactively)
            if let removed {
                HStack {
                    Text("Draft removed").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Undo", systemImage: "arrow.uturn.backward") {
                        queue.restore(removed.item, at: removed.index)
                        self.removed = nil
                    }
                }.padding(.horizontal, 16).padding(.top, 8)
            }
            HStack(spacing: 10) {
                TextField("Add a follow-up", text: $draft, axis: .vertical).lineLimit(1...5).workbenchField()
                Button("Add", systemImage: "plus") {
                    if let target = panel.session.voiceTarget {
                        queue.append(draft, to: target)
                        draft = ""
                    }
                }.disabled(
                    draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || panel.session.voiceTarget == nil)
            }.padding(16)
        }.workbenchActions().disabled(queue.sending != nil)
            .confirmationDialog(
                "Insert & Return", isPresented: Binding(get: { manual != nil }, set: { if !$0 { manual = nil } }),
                presenting: manual
            ) { item in
                Button("Insert & Return") { queue.send(item, in: panel.session) }
            } message: { item in
                Text(verbatim: VoiceInput.clean(item.text))
            }
    }
}
