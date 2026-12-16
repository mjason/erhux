import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
struct ReviewPreview {
    let store: ReviewStore

    @MainActor
    final class Handler: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler,
        WKScriptMessageHandlerWithReply
    {
        let remote: ReviewRemote
        let port: UInt16
        let path: String
        let data: Data
        let markdown: Bool
        let html: Bool
        let scripts: Bool
        let readResource: (String) async throws -> Data
        weak var store: ReviewStore?
        private var reportTask: Task<Void, Never>?
        private var navigation: PreviewWebView.Coordinator?
        var jobs = [ObjectIdentifier: Task<Void, Never>]()
        init(store: ReviewStore, readResource: ((String) async throws -> Data)? = nil) {
            remote = store.remote
            port = store.port
            path = port == 0 ? "/" + store.file : "/"
            data = store.bytes
            let operation = store.base == "last" ? "lastFile" : "read"
            self.readResource = readResource ?? { [remote] path in
                try await remote.fetch(operation, path)
            }
            markdown = ["md", "markdown"].contains(store.ext)
            html = store.isHTML
            scripts = store.scriptsEnabled
            self.store = store
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard markdown, message.frameInfo.isMainFrame, let string = message.body as? String else {
                return
            }
            #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(string, forType: .string)
            #else
                UIPasteboard.general.string = string
            #endif
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor (Any?, String?) -> Void
        ) {
            guard markdown, message.frameInfo.isMainFrame, message.name == "reviewSyntax",
                let args = message.body as? [String], args.count == 2, args[0].utf8.count < 64,
                let language = ReviewLanguage.named(args[0])
            else {
                replyHandler([], nil)
                return
            }
            Task {
                let runs = await ReviewSyntax.markdownRuns(args[1], language: language)
                replyHandler(runs.map { [$0.range.location, $0.range.length, $0.name] as [Any] }, nil)
            }
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = action.request.url, url.scheme == "review", url.host == "project" else {
                decisionHandler(.cancel)
                return
            }
            if port == 0 && url.path != path {
                if action.navigationType == .linkActivated && action.targetFrame?.isMainFrame == true {
                    store?.open(String(url.path.dropFirst()), preferDiff: false)
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
            jobs.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            let id = ObjectIdentifier(urlSchemeTask)
            jobs[id] = Task {
                defer { jobs[id] = nil }
                guard let url = urlSchemeTask.request.url, url.host == "project" else {
                    urlSchemeTask.didFailWithError(ErhuError.invalidFrame)
                    return
                }
                do {
                    let main = url.path == path
                    let ext = url.pathExtension.lowercased()
                    var mime = Self.mimeType(ext)
                    var bytes: Data
                    if port != 0 {
                        bytes = try await remote.fetch(
                            "dev", url.path(percentEncoded: true) + (url.query.map { "?" + $0 } ?? ""), port: port
                        )
                        if ext.isEmpty { mime = "text/html" }
                    } else if main {
                        bytes = data
                        if markdown {
                            mime = "text/html"
                            bytes = Data(
                                "<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><details><summary>\(String(localized: "Contents"))</summary></details><main></main>"
                                    .utf8)
                        }
                    } else {
                        guard !markdown || mime.hasPrefix("image/") else { throw ErhuError.invalidFrame }
                        bytes = try await readResource(String(url.path.dropFirst()))
                    }
                    if mime == "text/html" {
                        // Development server requests stay on the review: scheme.
                        let script = scripts && !markdown
                            ? "review: 'unsafe-inline'; connect-src review:" : "'none'"
                        let policy =
                            "default-src 'none'; base-uri 'none'; form-action 'none'; img-src review: data: blob:; style-src review: 'unsafe-inline'; font-src review: data:; script-src "
                            + script
                        let meta =
                            "<meta charset=utf-8><meta http-equiv=\"Content-Security-Policy\" content=\"" + policy
                            + "\">"
                        bytes = Data(("<!doctype html>" + meta).utf8) + bytes
                    }
                    guard !Task.isCancelled else { return }
                    urlSchemeTask.didReceive(
                        URLResponse(
                            url: url, mimeType: mime, expectedContentLength: bytes.count,
                            textEncodingName: mime.hasPrefix("text/") ? "utf-8" : nil))
                    urlSchemeTask.didReceive(bytes)
                    urlSchemeTask.didFinish()
                } catch {
                    guard !Task.isCancelled else { return }
                    if url.path == path { store?.error = error.localizedDescription }
                    urlSchemeTask.didFailWithError(error)
                }
            }
        }

        // Use the same HTTP origin, cookie and directory scope as erhu-wv.
        // Never register the project-wide review: scheme in this WebView.
        private func reportView(_ config: WKWebViewConfiguration) -> WKWebView {
            let view = WKWebView(frame: .zero, configuration: config)
            view.allowsBackForwardNavigationGestures = true
            let entry = (path as NSString).lastPathComponent
            let folder = (String(path.dropFirst()) as NSString).deletingLastPathComponent
            reportTask = Task { [weak self, weak view, data, readResource] in
                do {
                    let server = try LocalPreviewHTTP()
                    defer { server.stop() }
                    let page = try await server.start(entry: Data(entry.utf8))
                    guard !Task.isCancelled else { return }
                    if let view, let self {
                        navigation = PreviewWebView.Coordinator(origin: page.url)
                        view.navigationDelegate = navigation
                        PreviewWebView.load(page, in: view)
                    } else { return }
                    for await request in server.requests {
                        defer { request.connection.cancel() }
                        guard !Task.isCancelled else { return }
                        let name = request.path.isEmpty ? entry : String(data: request.path, encoding: .utf8)
                        var body: Data?
                        var mime = "application/octet-stream"
                        // LocalPreviewHTTP has already validated each path component.
                        if let name {
                            let resource = folder.isEmpty ? name : folder + "/" + name
                            body = name == entry ? data : try? await readResource(resource)
                            mime = Self.mimeType((name as NSString).pathExtension.lowercased())
                            // Workspace text is UTF-8. Do not let WebKit guess a legacy
                            // encoding for inline scripts containing non-ASCII filenames.
                            if mime.hasPrefix("text/") { mime += "; charset=utf-8" }
                        }
                        do {
                            try await request.reply(status: body == nil ? 404 : 200, mime: mime,
                                                    size: UInt64(body?.count ?? 0))
                            try await request.connection.sendBytes(request.head ? Data() : body ?? Data(), finish: true)
                        } catch {
                            // A cancelled fetch must not close the rest of the page.
                            continue
                        }
                    }
                } catch {
                    if !Task.isCancelled { self?.store?.error = error.localizedDescription }
                }
            }
            return view
        }

        private static func mimeType(_ ext: String) -> String {
            switch ext {
            case "js", "mjs": "text/javascript"
            case "css": "text/css"
            case "html", "htm": "text/html"
            case "json": "application/json"
            case "csv": "text/csv"
            default: UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
            }
        }

        func close(_ web: WKWebView) {
            reportTask?.cancel()
            PreviewWebView.close(web)
        }

        deinit { reportTask?.cancel() }

        func make() -> WKWebView {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            if scripts && html {
                return reportView(config)
            }
            config.setURLSchemeHandler(self, forURLScheme: "review")
            config.defaultWebpagePreferences.allowsContentJavaScript = scripts && !markdown
            if markdown {
                let content = config.userContentController
                content.add(self, name: "copyCode")
                content.addScriptMessageHandler(self, contentWorld: .page, name: "reviewSyntax")
                func resource(_ name: String, _ ext: String) -> String {
                    guard let url = Bundle.main.url(forResource: name, withExtension: ext) else { return "" }
                    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                }
                let style =
                    resource("Markdown", "style") + """
                        :root{color-scheme:dark}body{background:#141519;color:#e2e5ea;font:16px/1.65 -apple-system,sans-serif;padding:20px 6%;max-width:850px;margin:auto;overflow-wrap:anywhere}
                        h1,h2{border-bottom:1px solid #393c42;padding-bottom:.3em;line-height:1.3}
                        pre,code{font:14px/1.6 Menlo,monospace;background:#202329;border-radius:6px;padding:.15em .35em}
                        .syntax-type{color:#6cdae5}.syntax-keyword{color:#ff6686}.syntax-string{color:#ffa54c}
                        .syntax-comment{color:#979ba4}.syntax-function{color:#ad9eff}.syntax-attribute{color:#ffd560}
                        .syntax-property{color:#8fc7ff}
                        pre{padding:14px;overflow:auto}pre code{padding:0}button{float:right}img,svg{max-width:100%}
                        a,summary{color:#81bbff}details a{display:block}blockquote{border-left:3px solid #608dce;margin-left:0;padding-left:16px;color:#adb6c1}
                        table{border-collapse:collapse}td,th{padding:6px 14px;border:1px solid #444}
                        """
                func add(_ code: String) {
                    content.addUserScript(
                        WKUserScript(source: code, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
                }
                if data.range(of: Data("mermaid".utf8)) != nil { add(resource("Mermaid", "script")) }
                add(resource("Markdown", "script"))
                let args = [style, String(decoding: data, as: UTF8.self)]
                if let json = try? JSONEncoder().encode(args) {
                    add(
                        "const [css,mdText]=" + String(decoding: json, as: UTF8.self)
                            + ";document.head.appendChild(document.createElement('style')).textContent=css;renderReview(mdText)"
                    )
                }
            }
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            var url = URLComponents(string: "review://project")!
            url.path = path
            if let url = url.url { view.load(URLRequest(url: url)) }
            return view
        }
    }
    func makeCoordinator() -> Handler { Handler(store: store) }
}
#if os(macOS)
    extension ReviewPreview: NSViewRepresentable {
        func makeNSView(context: Context) -> WKWebView { context.coordinator.make() }
        func updateNSView(_ view: WKWebView, context: Context) {}
        static func dismantleNSView(_ view: WKWebView, coordinator: Handler) { coordinator.close(view) }
    }
#else
    extension ReviewPreview: UIViewRepresentable {
        func makeUIView(context: Context) -> WKWebView { context.coordinator.make() }
        func updateUIView(_ view: WKWebView, context: Context) {}
        static func dismantleUIView(_ view: WKWebView, coordinator: Handler) { coordinator.close(view) }
    }
#endif
