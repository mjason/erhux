import SwiftUI
import WebKit

/// A browser belongs to a document, never to a particular SwiftUI presentation.
/// Keeping the host view separate lets WebKit move between windows without a load.
@MainActor @Observable
final class WorkspaceBrowser: NSObject, WKNavigationDelegate {
    let web: WKWebView
    let tab: ReviewTab
    let scripts: Bool
    let client: String?
    let original: String
    var route: String
    private(set) var origin: URL?
    private(set) var generation = UUID()
    private(set) var target: VoiceTarget?
    private(set) var pane: UInt32?
    private(set) var ready = false
    var failure: String?
    var logs: [WebConsoleEntry] = []
    var picking = false
    var evalAllowed = false
    var picked: WebDesignAnnotation?
    var selectionBounds: CGRect?
    var annotations: [WebDesignAnnotation] = []
    @ObservationIgnored private var transport = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stopTunnel: (() -> Void)?
    @ObservationIgnored private var isLive: (() -> Bool)?
    private let receiver = Receiver()

    var address: String {
        guard tab.port != 0 else { return original }
        return original + (web.url?.path ?? "")
    }

    init(tab: ReviewTab, scripts: Bool, remote: ReviewRemote, route: String, session: TerminalSession?) {
        self.tab = tab
        self.scripts = scripts
        self.client = remote.client
        self.route = route
        self.original = tab.port == 0 ? tab.path : "http://localhost:\(tab.port)"
        self.target = session?.voiceTarget
        self.pane = session?.nativeStatus?.spc?.pane
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = scripts
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        if scripts {
            receiver.owner = self
            let content = web.configuration.userContentController
            content.add(receiver, name: WebAwarenessKit.consoleHandlerName)
            content.add(receiver, name: WebAwarenessKit.pickHandlerName)
            content.addUserScript(.init(source: WebAwarenessKit.bootstrapScript, injectionTime: .atDocumentStart,
                                        forMainFrameOnly: true))
        }
        start(remote)
    }

    func unbind() {
        target = nil
        pane = nil
        generation = UUID()
        evalAllowed = false
    }

    func bind(_ session: TerminalSession) {
        target = session.voiceTarget
        pane = session.nativeStatus?.spc?.pane
        generation = UUID()
        evalAllowed = false
    }

    func start(_ remote: ReviewRemote) {
        guard #available(macOS 26, iOS 26, *) else { return }
        cancelTransport()
        failure = nil
        ready = false
        origin = nil
        let file = tab
        let instance = transport
        task = Task { [weak self] in
            guard !Task.isCancelled, self?.transport == instance else { return }
            do {
                if file.port > 0 {
                    let pool = WorkspacePortTunnel(remotePort: file.port, remote: remote)
                    self?.stopTunnel = { pool.stop() }
                    self?.isLive = { pool.isRunning }
                    let base = try await pool.start()
                    guard !Task.isCancelled, let self else { pool.stop(); return }
                    origin = base
                    navigate(route)
                } else {
                    try await PreviewBridge.runWorkspace(path: file.path, remote: remote) { [weak self] page in
                        Task { @MainActor in
                            guard let self, self.transport == instance, self.task != nil else { return }
                            self.origin = page.url
                            PreviewWebView.load(page, in: self.web)
                        }
                    }
                    if !Task.isCancelled { self?.failure = ErhuError.disconnected.localizedDescription }
                }
            } catch {
                if !Task.isCancelled { self?.failure = error.localizedDescription }
            }
        }
    }

    func resume(remote: ReviewRemote, path: String) {
        if isLive?() == false || failure != nil {
            route = path
            start(remote)
        } else if path != route {
            navigate(path)
        }
    }

    func navigate(_ path: String) {
        route = path
        guard let origin, path.hasPrefix("/"),
              let url = URL(string: "http://127.0.0.1:\(origin.port ?? 80)" + path), matches(url) else { return }
        web.load(URLRequest(url: url))
    }

    func refresh(_ remote: ReviewRemote) {
        if isLive?() == false || failure != nil || origin == nil { start(remote) }
        else { web.reloadFromOrigin() }
    }

    private func cancelTransport() {
        transport = UUID()
        task?.cancel()
        task = nil
        stopTunnel?()
        stopTunnel = nil
        isLive = nil
    }

    func stop() {
        cancelTransport()
        generation = UUID()
        ready = false
        receiver.owner = nil
        web.configuration.userContentController.removeAllScriptMessageHandlers()
        PreviewWebView.close(web)
    }

    deinit { task?.cancel() }

    private func matches(_ url: URL?) -> Bool {
        guard let url, let origin else { return false }
        return url.scheme == origin.scheme && url.host == origin.host && url.port == origin.port
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard matches(action.request.url) else { return .cancel }
        if action.targetFrame == nil {
            webView.load(action.request)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        generation = UUID()
        ready = false
        picked = nil
        picking = false
        evalAllowed = false
        logs.removeAll()
        annotations.removeAll()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = matches(webView.url)
        failure = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failure = ErhuError.disconnected.localizedDescription
    }

    func design(_ enabled: Bool) {
        guard ready && scripts else { return }
        picking = enabled
        web.evaluateJavaScript(WebAwarenessKit.setDesignModeScript(enabled: enabled)) { [weak self] _, error in
            if error != nil { self?.picking = false }
        }
    }

    private final class Receiver: NSObject, WKScriptMessageHandler {
        weak var owner: WorkspaceBrowser?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let owner, message.webView === owner.web, message.frameInfo.isMainFrame,
                  owner.matches(message.frameInfo.request.url), let body = message.body as? [String: Any] else { return }
            owner.receive(body, name: message.name)
        }
    }

    static func sanitized(_ text: String) -> String {
        String(text.prefix(2000))
            .replacingOccurrences(of: #"[?#][^\s\"']+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(bearer\s+|(?:cookie|password|token|secret|api[_-]?key|authorization)[\"']?\s*[:=]\s*).*"#,
                                  with: "$1[redacted]", options: .regularExpression)
    }

    private func receive(_ body: [String: Any], name: String) {
        func string(_ key: String, limit: Int = 256) -> String? {
            guard let text = body[key] as? String else { return nil }
            return Self.sanitized(String(text.prefix(limit)))
        }
        if name == WebAwarenessKit.consoleHandlerName, let message = string("message", limit: 1500) {
            if logs.count >= 60 { logs.removeFirst() }
            logs.append(.init(level: string("level") == "network" ? .network : .error,
                              message: message, source: string("source")))
        } else if name == WebAwarenessKit.pickHandlerName, picking, let label = string("label"),
                  let selector = body["selector"] as? String, let rect = body["rect"] as? [Double], rect.count == 6,
                  rect.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }), rect[4] > 0, rect[5] > 0 {
            let sx = web.bounds.width / rect[4], sy = web.bounds.height / rect[5]
            selectionBounds = CGRect(x: rect[0] * sx, y: rect[1] * sy, width: rect[2] * sx, height: rect[3] * sy)
                .intersection(web.bounds)
            var styles = [String: String]()
            for (key, value) in (body["computedStyles"] as? [String: String] ?? [:]).prefix(12) {
                styles[String(key.prefix(40))] = String(value.prefix(80))
            }
            picked = .init(url: address, label: label, selector: String(selector.prefix(384)),
                           textSnippet: string("textSnippet") ?? "", sourceHint: string("sourceHint"),
                           componentName: string("componentName"), computedStyles: styles, bounds: string("bounds") ?? "")
            design(false)
        }
    }

    func snapshot(_ rect: CGRect? = nil) async throws -> Data {
        let revision = generation
        let config = WKSnapshotConfiguration()
        config.rect = (rect ?? web.bounds).intersection(web.bounds)
        guard ready, !config.rect.isEmpty else { throw ErhuError.disconnected }
        config.snapshotWidth = NSNumber(value: min(1440, config.rect.width))
        let image = try await web.takeSnapshot(configuration: config)
        #if os(macOS)
        let data = image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
        #else
        let data = image.pngData()
        #endif
        guard let data, data.count <= 16 << 20, generation == revision else { throw ErhuError.invalidFrame }
        return data
    }
}

private struct BrowserMount {
    let web: WKWebView
    #if os(macOS)
    typealias Container = NSView
    #else
    typealias Container = UIView
    #endif
    func attach(_ host: Container) {
        guard web.superview !== host else { return }
        web.removeFromSuperview()
        web.frame = host.bounds
        #if os(macOS)
        web.autoresizingMask = [.width, .height]
        #else
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #endif
        host.addSubview(web)
    }
}

#if os(macOS)
extension BrowserMount: NSViewRepresentable {
    func makeNSView(context: Context) -> Container { Container() }
    func updateNSView(_ host: Container, context: Context) { attach(host) }
}
#else
extension BrowserMount: UIViewRepresentable {
    func makeUIView(context: Context) -> Container { Container() }
    func updateUIView(_ host: Container, context: Context) { attach(host) }
}
#endif

struct WorkspaceBrowserView: View {
    let group: ReviewStore
    @State private var browser: WorkspaceBrowser?
    @Environment(\.scenePhase) private var phase
    var body: some View {
        ZStack {
            if let browser {
                BrowserMount(web: browser.web).id(ObjectIdentifier(browser))
                if let error = browser.failure {
                    VStack {
                        Text(error).font(.callout).multilineTextAlignment(.center)
                        Button("Retry") { browser.start(group.remote) }
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(white: 0.08))
                } else if !browser.ready { ProgressView() }
            }
        }
        .task(id: group.remote.client) { browser = group.openBrowser() }
        .onChange(of: phase) { _, value in
            if value == .active, let browser { browser.resume(remote: group.remote, path: browser.route) }
        }
    }
}
