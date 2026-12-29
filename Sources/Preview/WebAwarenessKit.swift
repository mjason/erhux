import Foundation

/// Console or network failure captured from an active `WKWebView` preview.
struct WebConsoleEntry: Identifiable, Codable, Equatable, Sendable {
    enum Level: String, Codable, Sendable {
        case error, warn, log, network
    }

    let id: UUID
    let timestamp: Date
    let level: Level
    let message: String
    let source: String?

    init(id: UUID = UUID(), timestamp: Date = Date(), level: Level, message: String, source: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.message = message
        self.source = source
    }
}

/// Element annotation collected in Design Mode before sending to a terminal agent.
struct WebDesignAnnotation: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let url: String
    let label: String
    let selector: String
    let textSnippet: String
    let sourceHint: String?
    let componentName: String?
    let htmlSnippet: String
    let computedStyles: [String: String]
    let bounds: String
    var note: String
    var screenshotPath: String?

    init(
        id: UUID = UUID(), url: String, label: String, selector: String, textSnippet: String,
        sourceHint: String? = nil, componentName: String? = nil, htmlSnippet: String = "",
        computedStyles: [String: String] = [:], bounds: String = "", note: String = "",
        screenshotPath: String? = nil
    ) {
        self.id = id
        self.url = url
        self.label = label
        self.selector = selector
        self.textSnippet = textSnippet
        self.sourceHint = sourceHint
        self.componentName = componentName
        self.htmlSnippet = htmlSnippet
        self.computedStyles = computedStyles
        self.bounds = bounds
        self.note = note
        self.screenshotPath = screenshotPath
    }
}

/// Query sent from the remote `erhu-web` CLI over a server-initiated `Offer(action: .web)` stream.
struct WebAgentQuery: Decodable, Sendable {
    let session: String?
    let pane: UInt32?
    let cmd: String
    let selector: String?
    let script: String?
    let target: String?
}

/// Shared scripts and prompt formatters powering ErhuX Web Awareness & Design Mode.
enum WebAwarenessKit {
    static let consoleHandlerName = "erhuWebConsole"
    static let pickHandlerName = "erhuWebPick"

    /// Formats Design Mode annotations into a concise, high-signal prompt for Claude Code / Codex.
    /// Set `includePageDetails` to `true` to also attach HTML snippets and computed CSS.
    static func formatForTerminal(
        annotations: [WebDesignAnnotation], includePageDetails: Bool = false, numbered: Bool = true
    ) -> String {
        var lines: [String] = []
        for (index, item) in annotations.enumerated() {
            var block: [String] = []
            let prefix = numbered ? "[\(index + 1)] " : ""
            block.append("\(prefix)\(item.label) (\(item.selector))")
            block.append("URL: \(item.url)")
            if let source = item.sourceHint, !source.isEmpty {
                block.append("Source: \(source)")
            } else if let comp = item.componentName, !comp.isEmpty {
                block.append("Component: \(comp)")
            }
            if !item.textSnippet.isEmpty {
                block.append("Text: \"\(item.textSnippet)\"")
            }
            if let shot = item.screenshotPath, !shot.isEmpty {
                block.append("Screenshot: \(shot)")
            }
            if !item.note.isEmpty {
                block.append("Feedback: \(item.note)")
            }
            if includePageDetails {
                if !item.bounds.isEmpty { block.append("Bounds: \(item.bounds)") }
                if !item.computedStyles.isEmpty {
                    let css = item.computedStyles.sorted { $0.key < $1.key }
                        .map { "\($0.key): \($0.value)" }.joined(separator: "; ")
                    block.append("Styles: \(css)")
                }
                if !item.htmlSnippet.isEmpty { block.append("HTML: \(item.htmlSnippet)") }
            }
            lines.append(block.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n\n")
    }

    /// Formats recent console/network failures so one tap sends them straight to the terminal agent.
    static func formatConsoleErrors(_ entries: [WebConsoleEntry], url: String) -> String {
        let header = "Browser errors on \(url):"
        let body = entries.suffix(12).map { entry in
            let src = entry.source.map { " (\($0))" } ?? ""
            return "- [\(entry.level.rawValue)] \(entry.message)\(src)"
        }.joined(separator: "\n")
        return "\(header)\n\(body)"
    }

    /// Inject at `.atDocumentStart` in `WKUserContentController` to capture runtime errors & failed fetches.
    static let bootstrapScript: String = """
    (() => {
      if (window.__erhuWebInstalled) return;
      window.__erhuWebInstalled = true;
      const post = (level, message, source) => {
        try {
          window.webkit?.messageHandlers?.\(consoleHandlerName)?.postMessage({
            level,
            message: String(message || '').slice(0, 2000),
            source: source ? String(source).slice(0, 256) : null
          });
        } catch {}
      };
      const origErr = console.error;
      console.error = function(...args) {
        post('error', args.map(a => {
          try { return typeof a === 'object' ? JSON.stringify(a) : String(a); } catch { return String(a); }
        }).join(' '), null);
        return origErr.apply(this, args);
      };
      window.addEventListener('error', (e) => {
        const src = e.filename ? `${e.filename}:${e.lineno}:${e.colno}` : null;
        post('error', e.message || 'Uncaught error', src);
      });
      window.addEventListener('unhandledrejection', (e) => {
        post('error', e.reason?.stack || e.reason?.message || String(e.reason), 'unhandledrejection');
      });
      const origFetch = window.fetch;
      if (typeof origFetch === 'function') {
        window.fetch = async function(input, init) {
          const url = typeof input === 'string' ? input : (input?.url || '');
          try {
            const res = await origFetch.apply(this, arguments);
            if (!res.ok) post('network', `HTTP ${res.status} ${res.statusText}`, url);
            return res;
          } catch (err) {
            post('network', err?.message || 'Fetch failed', url);
            throw err;
          }
        };
      }
    })();
    """

    /// Toggle Design Mode element picker inside `WKWebView`.
    /// Hover highlights the element; wheel up/down walks parent/child elements; click posts metadata to Swift.
    static func setDesignModeScript(enabled: Bool) -> String {
        """
        (() => {
          const id = '__erhu_design_overlay';
          const teardown = () => {
            if (window.__erhuDesignCleanup) { window.__erhuDesignCleanup(); window.__erhuDesignCleanup = null; }
            document.getElementById(id)?.remove();
          };
          if (!\(enabled ? "true" : "false")) { teardown(); return; }
          teardown();

          const box = document.createElement('div');
          box.id = id;
          Object.assign(box.style, {
            position: 'fixed', pointerEvents: 'none', zIndex: '2147483647',
            border: '2px solid #38bdf8', background: 'rgba(56,189,248,0.12)',
            borderRadius: '4px', transition: 'all 40ms ease-out', display: 'none'
          });
          document.documentElement.appendChild(box);

          let current = null;
          const paint = (el) => {
            if (!el || el === box) { box.style.display = 'none'; return; }
            const r = el.getBoundingClientRect();
            Object.assign(box.style, {
              display: 'block', left: r.left + 'px', top: r.top + 'px',
              width: r.width + 'px', height: r.height + 'px'
            });
          };
          const cssSelector = (el) => {
            if (el.id) return '#' + CSS.escape(el.id);
            const parts = [];
            let node = el;
            while (node && node.nodeType === 1 && parts.length < 5) {
              let seg = node.tagName.toLowerCase();
              if (node.classList.length) {
                seg += '.' + Array.from(node.classList).slice(0, 2).map(c => CSS.escape(c)).join('.');
              }
              parts.unshift(seg);
              node = node.parentElement;
            }
            return parts.join(' > ');
          };
          const reactHint = (el) => {
            const key = Object.keys(el).find(k => k.startsWith('__reactFiber$') || k.startsWith('__reactInternalInstance$'));
            let fiber = key ? el[key] : null;
            while (fiber) {
              const name = typeof fiber.type === 'function' ? (fiber.type.displayName || fiber.type.name) : null;
              const src = fiber._debugSource;
              if (src?.fileName) return { componentName: name, sourceHint: `${src.fileName}:${src.lineNumber}` };
              if (name) return { componentName: name, sourceHint: null };
              fiber = fiber.return;
            }
            return { componentName: null, sourceHint: null };
          };
          const onMove = (e) => { current = document.elementFromPoint(e.clientX, e.clientY); paint(current); };
          const onWheel = (e) => {
            if (!current) return;
            e.preventDefault();
            if (e.deltaY < 0 && current.parentElement) current = current.parentElement;
            else if (e.deltaY > 0 && current.firstElementChild) current = current.firstElementChild;
            paint(current);
          };
          const onClick = (e) => {
            if (!current || e.pointerType === 'touch') current = document.elementFromPoint(e.clientX, e.clientY);
            if (!current) return;
            e.preventDefault(); e.stopImmediatePropagation();
            const r = current.getBoundingClientRect();
            const cs = getComputedStyle(current);
            const styles = {};
            for (const k of ['display','position','font-size','color','background-color','padding','margin','gap','border-radius']) {
              styles[k] = cs.getPropertyValue(k);
            }
            const hint = reactHint(current);
            window.webkit?.messageHandlers?.\(pickHandlerName)?.postMessage({
              url: location.href,
              label: current.tagName.toLowerCase(),
              selector: cssSelector(current),
              textSnippet: current.closest('input,textarea,select,[contenteditable]') ? '' : (current.innerText || '').trim().slice(0, 120),
              sourceHint: hint.sourceHint,
              componentName: hint.componentName,
              rect: [r.x,r.y,r.width,r.height,innerWidth,innerHeight],
              computedStyles: styles,
              bounds: `${Math.round(r.x)},${Math.round(r.y)} ${Math.round(r.width)}x${Math.round(r.height)}`
            });
          };
          window.addEventListener('mousemove', onMove, true);
          window.addEventListener('wheel', onWheel, { capture: true, passive: false });
          window.addEventListener('click', onClick, true);
          window.__erhuDesignCleanup = () => {
            window.removeEventListener('mousemove', onMove, true);
            window.removeEventListener('wheel', onWheel, true);
            window.removeEventListener('click', onClick, true);
          };
        })();
        """
    }
}
