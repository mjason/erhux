import Neon
import SwiftTreeSitter
import SwiftUI

private actor ReviewQueries {
    static let shared = ReviewQueries()
    private var cache = [ReviewLanguage: LanguageConfiguration]()

    func configuration(_ language: ReviewLanguage) throws -> LanguageConfiguration {
        if let existing = cache[language] { return existing }
        let config = try language.configuration()
        cache[language] = config
        return config
    }
}

// One parser and tree per open document. Only immutable queries are shared between windows.
actor ReviewGrammar {
    private let parser = Parser()
    private var previous: (language: ReviewLanguage, text: String, tree: MutableTree)?

    func tokens(_ text: String, file: String, diff: ReviewDiff?) async -> [Token] {
        guard let language = ReviewLanguage.detect(file: file, text: text) else { return [] }
        return await tokens(text, language: language, diff: diff)
    }

    func tokens(_ text: String, language: ReviewLanguage, diff: ReviewDiff?) async -> [Token] {
        guard let config = try? await ReviewQueries.shared.configuration(language),
            let query = config.queries[.highlights], !Task.isCancelled,
            (try? parser.setLanguage(config.language)) != nil
        else { return [] }
        if let diff {
            return diff.tokens { fragment in
                guard let tree = parser.parse(fragment) else { return [] }
                return captures(in: tree, source: fragment, query: query)
            }
        }
        let tree: MutableTree?
        if let previous, previous.language == language {
            previous.tree.edit(Self.edit(from: previous.text, to: text))
            // Byte slicing works even if a chunk ends inside a Unicode grapheme.
            guard let data = text.data(using: .utf16LittleEndian) else {
                self.previous = nil
                return []
            }
            tree = parser.parse(tree: previous.tree) { start, _ in
                guard start < data.count else { return nil }
                return data.subdata(in: start..<min(start + 8192, data.count))
            }
        } else {
            tree = parser.parse(text)
        }
        guard let tree else {
            previous = nil
            return []
        }
        previous = (language, text, tree)
        return captures(in: tree, source: text, query: query)
    }

    // Compare against the last *parsed* snapshot, including when a debounce was cancelled.
    // Tree-sitter wants UTF-16 byte offsets and byte columns, TextKit uses UTF-16 units.
    static func edit(from original: String, to current: String) -> InputEdit {
        let a = Array(original.utf16)
        let b = Array(current.utf16)
        var start = 0
        while start < min(a.count, b.count), a[start] == b[start] { start += 1 }
        // Do not describe half of a surrogate pair as an unchanged prefix or suffix.
        if start > 0, UTF16.isLeadSurrogate(a[start - 1]) { start -= 1 }
        var oldEnd = a.count
        var newEnd = b.count
        while oldEnd > start, newEnd > start, a[oldEnd - 1] == b[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        if oldEnd < a.count, UTF16.isTrailSurrogate(a[oldEnd]) {
            oldEnd += 1
            newEnd += 1
        }
        func point(_ slice: ArraySlice<UInt16>, from position: Point) -> Point {
            var row = position.row
            var column = position.column
            for unit in slice {
                if unit == 10 {
                    row += 1
                    column = 0
                } else {
                    column += 2
                }
            }
            return Point(row: row, column: column)
        }
        let origin = point(a[..<start], from: Point(row: 0, column: 0))
        return InputEdit(
            startByte: UInt32(start * 2), oldEndByte: UInt32(oldEnd * 2), newEndByte: UInt32(newEnd * 2),
            startPoint: origin, oldEndPoint: point(a[start..<oldEnd], from: origin),
            newEndPoint: point(b[start..<newEnd], from: origin))
    }

    private func captures(in tree: MutableTree, source: String, query: Query) -> [Token] {
        let cursor = query.execute(in: tree)
        var result = [Token]()
        for match in cursor.resolve(with: .init(string: source)) {
            if Task.isCancelled { return [] }
            for capture in match.captures {
                guard let name = capture.name, !name.hasPrefix("_"), capture.range.length > 0 else { continue }
                let token = Token(name: name, range: capture.range)
                if ReviewSyntax.palette(token) != nil { result.append(token) }
            }
        }
        // Apply enclosing scopes first. Preserve query order at equal ranges.
        return result.sorted {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            return $0.range.length > $1.range.length
        }
    }
}

struct ReviewHighlight: Sendable {
    let length: Int
    let tokens: [Token]
}

enum ReviewSyntax {
    enum Palette: String {
        case type, keyword, string, comment, function, attribute, property

        var color: ReviewColor {
            switch self {
            case .type: .systemTeal
            case .keyword: .systemPink
            case .string: .systemOrange
            case .comment: .systemGray
            case .function: ReviewColor(red: 0.68, green: 0.62, blue: 1, alpha: 1)
            case .attribute: .systemYellow
            case .property: ReviewColor(red: 0.56, green: 0.78, blue: 1, alpha: 1)
            }
        }
    }

    static func palette(_ token: Token) -> Palette? {
        switch token.name {
        case "variable.builtin", "string.special.key", "text.uri", "text.reference": return .property
        case "text.title": return .function
        case "text.literal": return .string
        default: break
        }
        switch token.name.split(separator: ".").first {
        case "type", "number", "constant", "constructor", "boolean", "float": return .type
        case "keyword", "conditional", "repeat", "include", "exception", "modifier", "tag": return .keyword
        case "string", "character", "escape": return .string
        case "comment": return .comment
        case "function", "method": return .function
        case "attribute", "preproc", "label": return .attribute
        case "property", "field", "namespace", "module": return .property
        default: return nil
        }
    }

    static func color(for token: Token) -> ReviewColor? { palette(token)?.color }

    // Include the entire document for multiline grammar context. Apply changes only
    // between matching token runs, so an edit near the top needn't restyle the tail.
    static func provider(
        _ text: String, file: String, diff: ReviewDiff? = nil, grammar: ReviewGrammar = ReviewGrammar(),
        previous: ReviewHighlight? = nil
    ) -> TokenProvider {
        // Spell out Neon's default to avoid a Swift 6.3 SILGen crash on Intel macOS.
        TokenProvider(syncValue: { _ in nil }, asyncValue: { _, edit in
            await parse(text, file: file, diff: diff, grammar: grammar, previous: previous, edit: edit)
        })
    }

    static func parse(
        _ text: String, file: String, diff: ReviewDiff? = nil, grammar: ReviewGrammar = ReviewGrammar(),
        previous: ReviewHighlight? = nil, edit: NSRange? = nil
    ) async -> TokenApplication {
        let length = text.utf16.count
        guard length < 300_000, !Task.isCancelled else { return .noChange }
        let tokens = await grammar.tokens(text, file: file, diff: diff)
        guard !Task.isCancelled else { return .noChange }
        let whole = NSRange(location: 0, length: length)
        guard let previous, let edit else { return TokenApplication(tokens: tokens, range: whole) }
        let old = previous.tokens
        let delta = length - previous.length
        var prefix = 0
        while prefix < min(old.count, tokens.count), old[prefix] == tokens[prefix],
            NSMaxRange(tokens[prefix].range) <= edit.location
        { prefix += 1 }
        var start = edit.location
        if prefix < tokens.count { start = min(start, tokens[prefix].range.location) }
        if prefix < old.count { start = min(start, old[prefix].range.location) }
        var end = length
        for (a, b) in zip(old.dropFirst(prefix).reversed(), tokens.dropFirst(prefix).reversed()) {
            guard a.name == b.name, a.range.length == b.range.length,
                b.range.location >= NSMaxRange(edit), a.range.location + delta == b.range.location
            else { break }
            end = b.range.location
        }
        guard start >= 0, end >= start, end <= length else {
            return TokenApplication(tokens: tokens, range: whole)
        }
        let range = (text as NSString).lineRange(for: NSRange(location: start, length: end - start))
        return TokenApplication(tokens: tokens, range: range)
    }

    static func markdownRuns(_ text: String, language: ReviewLanguage) async -> [Token] {
        guard text.utf16.count < 300_000 else { return [] }
        let tokens = await ReviewGrammar().tokens(text, language: language, diff: nil)
        guard !tokens.isEmpty else { return [] }
        let styled = NSMutableAttributedString(string: text)
        let key = NSAttributedString.Key("reviewSyntax")
        for token in tokens {
            if let palette = palette(token) {
                styled.addAttribute(key, value: palette.rawValue, range: token.range)
            }
        }
        var runs = [Token]()
        styled.enumerateAttribute(key, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
            if let name = value as? String { runs.append(Token(name: name, range: range)) }
        }
        return runs
    }

    static func style(_ text: String, app: TokenApplication, diff: ReviewDiff?) async -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let content = NSMutableAttributedString(
            string: text,
            attributes: [
                .paragraphStyle: paragraph,
                .font: ReviewFont.monospacedSystemFont(ofSize: 14, weight: .regular),
                .foregroundColor: ReviewColor(white: 0.89, alpha: 1),
            ])
        for token in app.tokens {
            guard let color = color(for: token) else { continue }
            if NSMaxRange(token.range) <= content.length {
                content.addAttribute(.foregroundColor, value: color, range: token.range)
            }
        }
        if let diff {
            for row in diff.rows where !Task.isCancelled {
                if row.prefix > 0 {
                    content.addAttribute(
                        .foregroundColor, value: ReviewColor.systemGray,
                        range: NSRange(location: row.line.location, length: row.prefix))
                }
                let color: ReviewColor
                switch row.flag {
                case "+": color = .systemGreen
                case "-": color = .systemRed
                case "@": color = .systemBlue
                default: continue
                }
                content.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.19), range: row.line)
                content.addAttribute(
                    .foregroundColor, value: color,
                    range: NSRange(location: row.line.location + row.prefix, length: 1))
            }
        }
        return content
    }
}
