import SwiftUI
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#endif

struct OperationSheet: View {
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var showingPicker = false
    #endif
    @State private var started = false
    @State private var completed = false
    @State private var progress = ""
    @State private var message: String?
    @State private var failed = false
    @State private var page: PreviewPage?

    let operation: RemoteOperation
    let serverName: String
    private var offer: OperationOffer { operation.offer }

    private var title: String {
        switch offer.action {
        case .get: String(localized: "Download File")
        case .put: String(localized: "Upload File")
        case .preview: String(localized: "Web Preview")
        case .web: String(localized: "Web Inspection")
        }
    }

    private var symbol: String {
        switch offer.action {
        case .get: "arrow.down.circle"
        case .put: "arrow.up.circle"
        case .preview: "safari"
        case .web: "sparkles.rectangle.stack"
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let page {
                    PreviewWebView(page: page)
                } else {
                    VStack(spacing: 13) {
                        Image(systemName: symbol).font(.system(size: 29, weight: .light))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text(offer.displayName)
                            .font(.headline)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        if let message {
                            Text(message)
                                .foregroundStyle(failed ? Color.red : Color.secondary)
                                .multilineTextAlignment(.center)
                        } else if started {
                            ProgressView(progress.isEmpty ? String(localized: "Processing…") : progress)
                                .controlSize(.small)
                        } else {
                            Button(buttonTitle, systemImage: symbol, action: select)
                                .workspaceButtonStyle(prominent: true)
                                .controlSize(.large)
                                .buttonBorderShape(.capsule)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(page == nil ? title : offer.displayName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(completed || page != nil ? String(localized: "Close") : String(localized: "Cancel")) { dismiss() }
                }
            }
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showingPicker,
            allowedContentTypes: offer.action == .get ? [.folder] : [.item, .folder],
            allowsMultipleSelection: false
        ) { result in
            do {
                guard let url = try result.get().first else {
                    operation.reject()
                    dismiss()
                    return
                }
                choose(url)
            } catch {
                operation.reject()
                message = error.localizedDescription
                failed = true
                completed = true
            }
        } onCancellation: {
            operation.reject()
            dismiss()
        }
        #endif
        .task {
            for await update in operation.updates {
                switch update {
                case .progress(let text): progress = text
                case .preview(let value):
                    #if os(macOS)
                    completed = true
                    PreviewWindow.show(page: value, serverName: serverName, operation: operation)
                    dismiss()
                    return
                    #else
                    page = value
                    #endif
                case .finished(let text):
                    completed = true
                    if let text { message = text }
                    else if !failed { dismiss() }
                case .failed(let text):
                    completed = true
                    failed = true
                    page = nil
                    message = text
                }
            }
        }
        .onDisappear {
            if !completed {
                if started { operation.cancel() }
                else { operation.reject() }
            }
        }
    }

    private var buttonTitle: String {
        switch offer.action {
        case .get: String(localized: "Choose Destination Folder")
        case .put: String(localized: "Choose a File or Folder")
        case .preview: String(localized: "Open Preview")
        case .web: String(localized: "Allow")
        }
    }

    private func select() {
        if offer.action == .preview {
            started = true
            operation.choose(.preview)
        } else {
            #if os(macOS)
            let panel = NSOpenPanel()
            panel.title = buttonTitle
            panel.prompt = offer.action == .get ? String(localized: "Save Here") : String(localized: "Upload")
            panel.canChooseFiles = offer.action == .put
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = offer.action == .get
            panel.resolvesAliases = false
            let selection: (NSApplication.ModalResponse) -> Void = { response in
                if response == .OK, let url = panel.url {
                    choose(url)
                } else {
                    operation.reject()
                    dismiss()
                }
            }
            panel.begin(completionHandler: selection)
            #else
            showingPicker = true
            #endif
        }
    }

    private func choose(_ url: URL) {
        started = true
        operation.choose(offer.action == .get ? .download(url) : .upload(url))
    }
}

@MainActor
struct PreviewWebView {
    let page: PreviewPage

    func makeWebView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        Self.load(page, in: web)
        return web
    }

    static func load(_ page: PreviewPage, in web: WKWebView) {
        let properties: [HTTPCookiePropertyKey: Any] = [
            .name: page.cookieName, .value: page.cookieValue,
            .domain: "127.0.0.1", .path: "/", .discard: "TRUE",
            HTTPCookiePropertyKey("HttpOnly"): "TRUE"
        ]
        if let cookie = HTTPCookie(properties: properties) {
            web.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { [weak web] in
                web?.load(URLRequest(url: page.url, cachePolicy: .reloadIgnoringLocalCacheData))
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(origin: page.url) }

    static func close(_ web: WKWebView) {
        web.stopLoading()
        web.navigationDelegate = nil
        let store = web.configuration.websiteDataStore
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let origin: URL
        init(origin: URL) { self.origin = origin }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, url.scheme == origin.scheme,
                  url.host == origin.host, url.port == origin.port else { return .cancel }
            if action.targetFrame == nil {
                webView.load(action.request)
                return .cancel
            }
            return .allow
        }
    }
}

#if os(macOS)
extension PreviewWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) { close(nsView) }
}
#else
extension PreviewWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) { close(uiView) }
}
#endif
