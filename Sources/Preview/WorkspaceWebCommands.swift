import SwiftUI
import WebKit

extension WebAgentQuery {
    static let commands: Set<String> = ["screenshot", "console", "dom", "annotations", "eval", "open"]

    var link: TerminalLinkTarget? {
        guard let target, !target.isEmpty else { return nil }
        let input = UInt16(target) != nil ? "http://localhost:" + target : target
        switch TerminalLinkResolver.parseLink(input) {
        case .localPort(let port, _, let url) where url.scheme == "http" && port > 0:
            return TerminalLinkResolver.parseLink(input)
        case .remotePath(let raw, _, _) where ["htm", "html"].contains((raw as NSString).pathExtension.lowercased()):
            return .remotePath(raw: raw, line: nil, endLine: nil)
        default: return nil
        }
    }
}

@MainActor
struct WebConsent: Identifiable {
    let operation: RemoteOperation
    let query: WebAgentQuery
    let target: VoiceTarget
    let page: WorkspaceBrowser?
    let generation: UUID?
    let url: URL?
    let deadline = ContinuousClock.now.advanced(by: .seconds(26))
    nonisolated var id: UUID { operation.id }

    func valid(in desk: WorkspaceDesk) -> Bool {
        guard let session = desk.terminal(for: target), session.voiceTarget == target, ContinuousClock.now < deadline,
              let pane = query.pane, pane == session.nativeStatus?.spc?.pane, query.session == target.session else { return false }
        if query.cmd == "open" { return query.link != nil }
        guard let page, page.ready, page.failure == nil, page.generation == generation, page.web.url == url,
              page.target == target, page.pane == pane, desk.webPages(for: target, pane: pane).count == 1,
              desk.webPages(for: target, pane: pane).first === page else { return false }
        return query.cmd != "eval" || page.evalAllowed
    }

    func approve(in desk: WorkspaceDesk, serverID: UUID) async {
        do {
            guard valid(in: desk), let session = desk.terminal(for: target) else { throw ErhuError.disconnected }
            if query.cmd == "open", let link = query.link {
                await desk.open(session: session, id: serverID, target: link)
                guard desk.failure == nil, session.voiceTarget == target else { throw ErhuError.disconnected }
                operation.choose(.web(Data("Opened".utf8)))
            } else if let page {
                let data = try await page.answer(query)
                guard valid(in: desk), data.count <= 16 << 20 else { throw ErhuError.invalidFrame }
                operation.choose(.web(data))
            } else { operation.reject() }
        } catch { operation.choose(.denied("Preview request failed or page changed")) }
    }
}

extension WorkspaceDesk {
    func webPages(for target: VoiceTarget, pane: UInt32) -> [WorkspaceBrowser] {
        guard let current else { return [] }
        return current.all.compactMap { group in
            let visible = current.detached.contains { $0 === group } ||
                (inspector && (group === current.active || current.paired))
            guard visible, let page = group.browser, page.target == target, page.pane == pane,
                  page.ready && page.failure == nil && page.web.window != nil else { return nil }
            return page
        }
    }

    func receiveWeb(_ operation: RemoteOperation, session: TerminalSession) {
        guard let query = operation.query, let origin = session.voiceTarget,
              query.session == origin.session, let pane = query.pane, pane == session.nativeStatus?.spc?.pane,
              pendingWeb == nil, !feedback.visible else {
            operation.choose(.denied("No matching active terminal pane or client busy"))
            return
        }
        let matches = webPages(for: origin, pane: pane)
        if query.cmd != "open" && matches.count != 1 {
            operation.choose(.denied(matches.isEmpty ? "No bound preview" : "Multiple previews. Select one page first."))
            return
        }
        let page = query.cmd == "open" ? nil : matches.first
        guard query.cmd != "eval" || (page?.evalAllowed == true && query.script?.isEmpty == false) else {
            operation.choose(.denied("Enable script requests on this preview first"))
            return
        }
        let prompt = WebConsent(operation: operation, query: query, target: origin,
                                page: page, generation: page?.generation, url: page?.web.url)
        guard prompt.valid(in: self) else { operation.choose(.denied("Unsupported preview request")); return }
        pendingWeb = prompt
    }
}

struct WebConsentSheet: View {
    let request: WebConsent
    let desk: WorkspaceDesk
    let serverID: UUID
    @State private var handled = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Remote Preview Request", systemImage: "globe").font(.headline)
            Text(verbatim: "erhu-web " + request.query.cmd).font(.body.monospaced())
            Text(verbatim: request.page?.address ?? request.query.target ?? "").textSelection(.enabled)
            if let detail = request.query.script ?? request.query.selector {
                ScrollView { Text(verbatim: detail).font(.callout.monospaced()).textSelection(.enabled) }
                    .frame(maxHeight: 220)
            }
            if request.query.cmd == "eval" {
                Text("This script can read and change the page. Its result will be sent to the terminal.").foregroundStyle(.orange)
            } else if request.query.cmd != "open" {
                Text("The requested page data will be sent to the remote terminal.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Decline", role: .cancel) { desk.pendingWeb = nil }
                Button("Allow Once") {
                    handled = true
                    desk.pendingWeb = nil
                    Task { await request.approve(in: desk, serverID: serverID) }
                }.disabled(!request.valid(in: desk)).workspaceButtonStyle(prominent: true)
            }
        }
        .padding(20).preferredColorScheme(.dark)
        #if os(macOS)
        .frame(width: 460)
        #endif
        .task {
            do { try await Task.sleep(until: request.deadline, clock: .continuous) } catch { return }
            if desk.pendingWeb?.id == request.id { desk.pendingWeb = nil }
        }
        .onDisappear { if !handled { request.operation.reject() } }
    }
}

extension WorkspaceBrowser {
    func answer(_ query: WebAgentQuery) async throws -> Data {
        switch query.cmd {
        case "screenshot": return try await snapshot()
        case "console": return try JSONEncoder().encode(logs)
        case "annotations": return try JSONEncoder().encode(annotations)
        case "dom":
            // Return a bounded structural description without form values, cookies, or raw HTML.
            let script = """
            const root = selector ? document.querySelector(selector) : document.body;
            if (!root) return "[]";
            const nodes = [root, ...Array.from(root.querySelectorAll("*")).slice(0, 400)];
            return JSON.stringify(nodes.filter(e => !e.closest("input,textarea,select,script,style,[contenteditable]"))
                .map(e => ({tag:e.tagName,id:e.id.slice(0,100),role:e.getAttribute("role"),
                    text:e.children.length ? "" : (e.textContent || "").slice(0,160)})));
            """
            let result = try await web.callAsyncJavaScript(script, arguments: ["selector": query.selector ?? ""],
                                                          in: nil, contentWorld: .page)
            return Data((result as? String ?? "[]").utf8)
        case "eval":
            guard evalAllowed, scripts, let script = query.script else { throw ErhuError.invalidFrame }
            let result = try await web.evaluateJavaScript(script)
            if let result { return try JSONSerialization.data(withJSONObject: result, options: .fragmentsAllowed) }
            return Data("null".utf8)
        default: throw ErhuError.invalidFrame
        }
    }
}

struct BrowserTools: View {
    @Bindable var browser: WorkspaceBrowser
    let desk: WorkspaceDesk
    let group: ReviewStore

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .frame(width: ReviewMetrics.hit, height: ReviewMetrics.control)
            .contentShape(Rectangle())
    }

    var body: some View {
        HStack(spacing: 4) {
            Button { browser.refresh(group.remote) } label: { icon("arrow.clockwise") }
                .help("Refresh").accessibilityLabel("Refresh")
            Text(verbatim: browser.address).lineLimit(1).truncationMode(.middle).font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !browser.logs.isEmpty {
                Button {
                    desk.feedback.add(WebAwarenessKit.formatConsoleErrors(browser.logs, url: browser.address),
                                      to: browser.target)
                } label: {
                    Label("\(browser.logs.count)", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }.help("Add Browser Errors")
            }
            Button {
                browser.design(!browser.picking)
            } label: {
                Image(systemName: "scope").foregroundStyle(browser.picking ? WorkspaceTheme.accent : .primary)
                    .frame(width: ReviewMetrics.hit, height: ReviewMetrics.control)
                    .background(WorkspaceTheme.accent.opacity(browser.picking ? 0.18 : 0), in: Capsule())
                    .contentShape(Rectangle())
            }
            .disabled(!browser.scripts || !browser.ready).accessibilityLabel("Pick Element").help("Pick Element")
            Menu {
                Button("Bind to Current Terminal", systemImage: "link") {
                    guard let session = desk.session else { return }
                    for page in group.workspace?.all.flatMap({ $0.browsers.values }) ?? []
                        where page !== browser && page.target == session.voiceTarget &&
                              page.pane == session.nativeStatus?.spc?.pane {
                        page.unbind()
                    }
                    browser.bind(session)
                }
                Toggle("Allow Script Requests", isOn: $browser.evalAllowed).disabled(!browser.scripts)
                Button("Add Page Screenshot", systemImage: "camera") {
                    Task {
                        do {
                            let image = try await browser.snapshot()
                            desk.feedback.add(browser.address, image: image, to: browser.target)
                        } catch { group.error = error.localizedDescription }
                    }
                }
                Button("Clear Errors", systemImage: "trash") { browser.logs.removeAll() }
            } label: { icon("ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Preview Actions")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .frame(minHeight: ReviewMetrics.control)
        .background(Color(white: 0.115))
        .onChange(of: browser.picked?.id) { _, _ in
            guard let item = browser.picked else { return }
            let revision = browser.generation
            let rect = browser.selectionBounds
            Task {
                let data = rect == nil ? nil : try? await browser.snapshot(rect)
                guard browser.generation == revision, browser.picked?.id == item.id else { return }
                browser.annotations.append(item)
                if browser.annotations.count > 50 { browser.annotations.removeFirst() }
                let description = WebAwarenessKit.formatForTerminal(annotations: [item], numbered: false)
                let details = WebAwarenessKit.formatForTerminal(annotations: [item], includePageDetails: true, numbered: false)
                desk.feedback.add(description, details: details, image: data, to: browser.target)
                browser.picked = nil
            }
        }
    }
}
