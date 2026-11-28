import SwiftUI

struct CodexWorkspaceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var workspace: CodexWorkspace
    @State private var search = ""
    @State private var atBottom = true
    let serverName: String

    init(server: SavedServer) {
        serverName = server.displayName
        _workspace = State(initialValue: CodexWorkspace(profile: server.profile))
    }

    var body: some View {
        Group {
            #if os(macOS)
            NavigationSplitView {
                library.navigationSplitViewColumnWidth(min: 210, ideal: 255, max: 340)
            } detail: {
                NavigationStack {
                    if let thread = workspace.selected {
                        detail(thread).id(thread.id)
                    } else {
                        ContentUnavailableView("选择一个对话", systemImage: "bubble.left.and.bubble.right")
                            .toolbar { closeButton }
                    }
                }
            }
            .frame(minWidth: 700, idealWidth: 920, minHeight: 450, idealHeight: 650)
            #else
            NavigationStack {
                library.navigationDestination(isPresented: Binding(
                    get: { workspace.selected != nil },
                    set: { if !$0 { workspace.select(nil) } }
                )) {
                    if let thread = workspace.selected { detail(thread).id(thread.id) }
                }
            }
            #endif
        }
        .task { workspace.connect() }
        .onDisappear { workspace.disconnect() }
    }

    private var visibleThreads: [CodexThread] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return workspace.threads }
        return workspace.threads.filter {
            [$0.title, $0.directory, $0.preview].contains { $0.localizedStandardContains(query) }
        }
    }

    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("返回终端", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .keyboardShortcut(.cancelAction)
        }
    }

    private var library: some View {
        List {
            if let error = workspace.error, workspace.selected == nil { notice(error) }
            Section(serverName) {
                ForEach(visibleThreads) { thread in
                    Button {
                        workspace.select(thread)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(thread.title).font(.headline).lineLimit(2)
                                if !thread.directory.isEmpty {
                                    Label((thread.directory as NSString).lastPathComponent, systemImage: "folder")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if thread.status == "active" {
                                Image(systemName: "waveform").foregroundStyle(Color.accentColor).accessibilityLabel("运行中")
                            }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(workspace.selected?.id == thread.id ? Color.accentColor.opacity(0.12) : nil)
                }
                if workspace.hasMoreThreads {
                    Button("加载更多对话") { workspace.loadThreads(more: true) }
                        .disabled(workspace.listing)
                }
            }
        }
        .overlay {
            if workspace.threads.isEmpty && (workspace.connecting || workspace.listing) {
                ProgressView("正在加载对话…")
            } else if visibleThreads.isEmpty && workspace.ready && workspace.error == nil && !workspace.hasMoreThreads {
                ContentUnavailableView(search.isEmpty ? "暂无对话" : "没有匹配的对话",
                                       systemImage: search.isEmpty ? "bubble.left" : "magnifyingglass")
            }
        }
        .searchable(text: $search, prompt: "搜索对话或目录")
        .navigationTitle("Codex")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("刷新", systemImage: "arrow.clockwise") { workspace.loadThreads() }
                    .disabled(!workspace.ready || workspace.listing)
            }
            #if os(iOS)
            closeButton
            #endif
        }
    }

    private func notice(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(error, systemImage: "exclamationmark.circle").font(.callout)
            if !workspace.ready, !workspace.connecting {
                Button("重新连接", action: workspace.connect)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ thread: CodexThread) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if let error = workspace.error { notice(error) }
                    if !thread.directory.isEmpty {
                        Label(thread.directory, systemImage: "folder")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if workspace.hasMoreHistory && workspace.controlling {
                        Button("加载更早的消息") { workspace.loadHistory(older: true) }
                            .disabled(workspace.loadingHistory)
                    }
                    if workspace.loadingHistory && workspace.messages.isEmpty {
                        ProgressView("正在加载历史…")
                    } else if workspace.messages.isEmpty && !thread.preview.isEmpty {
                        ThreadMarkdown(text: thread.preview)
                    }
                    ForEach(workspace.messages) { message in
                        ThreadMessageBubble(message: message, streaming: workspace.isStreaming(message))
                    }
                    if workspace.controlling {
                        ForEach(workspace.approvals) { approvalCard($0) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .onAppear { atBottom = true }
                        .onDisappear { atBottom = false }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .conversationBottomBar {
                VStack(alignment: .trailing, spacing: 8) {
                    if !atBottom && !workspace.messages.isEmpty {
                        Button {
                            withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                        } label: {
                            Image(systemName: "arrow.down")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassPanel(in: Circle())
                        .accessibilityLabel("跳到最新消息")
                    }
                    if workspace.controlling {
                        ThreadComposer(workspace: workspace)
                    } else {
                        Button(action: workspace.claim) {
                            Label(workspace.claiming ? "正在连接…" : "继续对话", systemImage: "bubble.left.and.text.bubble.right")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.plain)
                        .glassPanel(in: Capsule())
                        .disabled(!workspace.ready || workspace.claiming)
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: workspace.messages.last?.text) {
                if atBottom && workspace.controlling { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
        .navigationTitle(thread.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if workspace.controlling {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("释放控制", systemImage: "rectangle.portrait.and.arrow.right", action: workspace.release)
                    } label: { Label("对话操作", systemImage: "ellipsis") }
                }
            }
            closeButton
        }
    }

    private func approvalCard(_ approval: CodexApproval) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(approval.heading, systemImage: "exclamationmark.shield")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            if !approval.detail.isEmpty {
                Text(approval.detail)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            if approval.decisions.isEmpty {
                Text("释放控制后，可在主机的 Codex TUI 处理此请求。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    ForEach(approval.decisions, id: \.self) { decision in
                        Button(decision == "accept" ? "允许本次" : decision == "decline" ? "拒绝" : "取消") {
                            workspace.reply(approval, decision: decision)
                        }
                        .buttonStyle(.bordered)
                        .disabled(workspace.replyingTo.contains(approval.id))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.orange.opacity(0.3)) }
    }

}

private extension View {
    @ViewBuilder
    func conversationBottomBar(@ViewBuilder content: () -> some View) -> some View {
        if #available(iOS 26, macOS 26, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: content)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0, content: content)
        }
    }
}
