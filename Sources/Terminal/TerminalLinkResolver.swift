import Foundation

/// Structured target produced when clicking an OSC 8 hyperlink or plain-text path/URL in the terminal.
enum TerminalLinkTarget: Equatable, Sendable {
    /// External HTTP/HTTPS URL (open in system browser or embedded web pane).
    case web(URL)
    /// Remote server loopback URL such as `http://localhost:5173/app` (open via `WorkspacePortTunnel`).
    case localPort(port: UInt16, path: String, original: URL)
    /// Remote filesystem path (`~/...`, `/abs/...`, `./rel/...`, `file://...`) with optional line range.
    case remotePath(raw: String, line: Int?, endLine: Int?)
}

/// Parses OSC 8 hyperlinks and hit-tests visible terminal rows (CJK display-width aware)
/// for clickable file paths and web URLs.
enum TerminalLinkResolver {
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>\"'`\u3000-\u303f\uff00-\uffef]+"#,
        options: [.caseInsensitive]
    )

    private static let pathRegex = try! NSRegularExpression(
        pattern: #"(?<![\w:/])(?:(?:~/|\.\.?/|/|[\p{L}\p{N}._-]+/)[\p{L}\p{N}._/\-~+]+\.[A-Za-z0-9]{1,12}|[\p{L}\p{N}._-]+\.(?:swift|rs|py|js|jsx|ts|tsx|md|html?|css|json|toml|go|c|cpp|h|java|rb|sh|ya?ml|txt|png|jpe?g|pdf))(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)?(?![\w/])"#,
        options: [.caseInsensitive]
    )

    static func parseLink(_ raw: String) -> TerminalLinkTarget? {
        let trimmed = trimSurroundingPunctuation(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            if scheme == "http" || scheme == "https" {
                if let host = url.host?.lowercased(),
                   host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host == "0.0.0.0",
                   let port = resolvedPort(for: url) {
                    let path = normalizedPathAndQuery(for: url)
                    return .localPort(port: port, path: path, original: url)
                }
                return .web(url)
            }
            if scheme == "file" {
                let (line, endLine) = parseFragmentLines(url.fragment)
                return .remotePath(raw: url.path, line: line, endLine: endLine)
            }
        }

        let (path, line, endLine) = splitLineSuffix(trimmed)
        guard !path.isEmpty else { return nil }
        return .remotePath(raw: path, line: line, endLine: endLine)
    }

    static func hitTest(line: String, column: Int) -> TerminalLinkTarget? {
        guard column >= 0, !line.isEmpty else { return nil }
        guard let utf16Offset = utf16Offset(in: line, forDisplayColumn: column) else { return nil }
        let nsLine = line as NSString
        let fullRange = NSRange(location: 0, length: nsLine.length)

        // 1. Prefer HTTP/HTTPS URLs first so `http://.../file.html` is not misclassified as a path.
        for match in urlRegex.matches(in: line, range: fullRange) where NSLocationInRange(utf16Offset, match.range) {
            let candidate = trimTrailingPunctuation(nsLine.substring(with: match.range))
            if let target = parseLink(candidate) {
                return target
            }
        }

        // 2. Match remote file paths including `~/...`, `/abs/...`, `./rel/...`, `dir/file.ext:42`.
        for match in pathRegex.matches(in: line, range: fullRange) where NSLocationInRange(utf16Offset, match.range) {
            let candidate = trimTrailingPunctuation(nsLine.substring(with: match.range))
            if let target = parseLink(candidate) {
                return target
            }
        }

        return nil
    }

    /// Maps a 0-based terminal cell column to a UTF-16 offset in `line`, accounting for 2-cell CJK/wide glyphs.
    static func utf16Offset(in line: String, forDisplayColumn targetColumn: Int) -> Int? {
        var col = 0
        var utf16 = 0
        for ch in line {
            let width = displayWidth(of: ch)
            if targetColumn >= col && targetColumn < col + max(width, 1) {
                return utf16
            }
            col += width
            utf16 += ch.utf16.count
        }
        return nil
    }

    private static func displayWidth(of ch: Character) -> Int {
        guard let scalar = ch.unicodeScalars.first else { return 1 }
        let v = scalar.value
        if v < 0x20 || v == 0x7F { return 0 }
        // East Asian Wide / Fullwidth ranges & common emoji blocks.
        if (0x1100...0x115F).contains(v)
            || (0x2E80...0x303E).contains(v)
            || (0x3040...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x1F300...0x1FAFF).contains(v)
            || (0x20000...0x3FFFD).contains(v) {
            return 2
        }
        return 1
    }

    private static func resolvedPort(for url: URL) -> UInt16? {
        if let port = url.port, (1...65535).contains(port) {
            return UInt16(port)
        }
        switch url.scheme?.lowercased() {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }

    private static func normalizedPathAndQuery(for url: URL) -> String {
        var result = url.path.isEmpty ? "/" : url.path(percentEncoded: true)
        if let query = url.query(percentEncoded: true), !query.isEmpty { result += "?\(query)" }
        if let fragment = url.fragment(percentEncoded: true), !fragment.isEmpty { result += "#\(fragment)" }
        return result
    }

    private static func parseFragmentLines(_ fragment: String?) -> (Int?, Int?) {
        guard let fragment, fragment.hasPrefix("L") || fragment.hasPrefix("l") else { return (nil, nil) }
        let body = String(fragment.dropFirst())
        let parts = body.split(separator: "-", maxSplits: 1)
        let start = parts.first.flatMap { Int($0) }
        let end = parts.count > 1
            ? Int(parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "Ll")))
            : nil
        return (start, end)
    }

    private static func splitLineSuffix(_ raw: String) -> (String, Int?, Int?) {
        if let hashIndex = raw.lastIndex(of: "#") {
            let frag = String(raw[raw.index(after: hashIndex)...])
            let (start, end) = parseFragmentLines(frag)
            if start != nil {
                return (String(raw[..<hashIndex]), start, end)
            }
        }
        // Check `:line:col` or `:line`
        if let lastColon = raw.lastIndex(of: ":"),
           let num = Int(raw[raw.index(after: lastColon)...]) {
            let prefix = String(raw[..<lastColon])
            if let prevColon = prefix.lastIndex(of: ":"),
               let lineNum = Int(prefix[prefix.index(after: prevColon)...]) {
                return (String(prefix[..<prevColon]), lineNum, nil)
            }
            return (prefix, num, nil)
        }
        return (raw, nil, nil)
    }

    private static func trimSurroundingPunctuation(_ text: String) -> String {
        trimTrailingPunctuation(text.trimmingCharacters(in: CharacterSet(charactersIn: "`\"'<>")))
    }

    private static func trimTrailingPunctuation(_ text: String) -> String {
        var out = text
        while let last = out.last {
            if ".,;:!?。，；：！？）】》".contains(last) {
                out.removeLast()
            } else if last == ")" && out.filter({ $0 == ")" }).count > out.filter({ $0 == "(" }).count {
                out.removeLast()
            } else if last == "]" && out.filter({ $0 == "]" }).count > out.filter({ $0 == "[" }).count {
                out.removeLast()
            } else if last == "}" && out.filter({ $0 == "}" }).count > out.filter({ $0 == "{" }).count {
                out.removeLast()
            } else {
                break
            }
        }
        return out
    }
}
