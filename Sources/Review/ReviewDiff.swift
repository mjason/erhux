import Foundation
import Neon

struct ReviewDiff {
    struct Row {
        let line: NSRange
        let prefix: Int
        let flag: String
        var oldLine: Int?
        var newLine: Int?
    }
    private(set) var rows = [Row]()
    var display = ""
    var added = 0
    var removed = 0
    var hunks = [NSRange]()

    init(_ patch: String, untracked: Bool = false) {
        var left = 0
        var right = 0
        var offset = 0
        func header(_ value: String) {
            rows.append(Row(line: NSRange(location: offset, length: value.utf16.count + 1), prefix: 0, flag: "@"))
            hunks.append(NSRange(location: offset, length: value.utf16.count))
            display += value + "\n"
            offset += value.utf16.count + 1
        }
        if untracked {
            header(String(localized: "@@ New File @@"))
            right = 1
        }
        let lines = patch.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n", omittingEmptySubsequences: false)
        for (i, row) in lines.enumerated() {
            if Task.isCancelled { return }
            if !untracked && row.hasPrefix("@@ ") {
                let fields = row.split(separator: " ")
                guard fields.count >= 4 else { continue }
                func line(_ value: Substring) -> Int {
                    Int(value.dropFirst().prefix(while: { $0.isNumber })) ?? 0
                }
                left = line(fields[1])
                right = line(fields[2])
                header(String(row))
                continue
            }
            if hunks.isEmpty || row.isEmpty && i == lines.count - 1 { continue }
            let flag = untracked ? "+" : String(row.prefix(1))
            guard flag == "+" || flag == "-" || flag == " " else { continue }
            let text = untracked ? row : row.dropFirst()
            func column(_ n: Int?) -> String {
                let s = n.map(String.init) ?? ""
                return String(repeating: " ", count: max(0, 5 - s.count)) + s
            }
            let prefix = column(flag == "+" ? nil : left) + column(flag == "-" ? nil : right) + " "
            let value = prefix + flag + " " + text + "\n"
            if offset < 300_000 {
                rows.append(
                    Row(
                        line: NSRange(location: offset, length: value.utf16.count), prefix: prefix.utf16.count,
                        flag: flag, oldLine: flag == "+" ? nil : left, newLine: flag == "-" ? nil : right))
            }
            display += value
            offset += value.utf16.count
            if flag == "+" { added += 1 } else { left += 1 }
            if flag == "-" { removed += 1 } else { right += 1 }
        }
        if hunks.isEmpty { display = patch }
    }
}

extension ReviewDiff {
    // Parse old and new hunk bodies independently. Prefixes never enter the grammar.
    func tokens(parse: (String) -> [Token]) -> [Token] {
        var result = [Token]()
        let raw = display as NSString
        func side(_ hunk: ArraySlice<Row>, old: Bool) {
            var source = ""
            var mapping = [(input: NSRange, output: Int)]()
            var start = 0
            for row in hunk where row.flag != (old ? "+" : "-") {
                let offset = row.prefix + 2
                let range = NSRange(location: row.line.location + offset, length: row.line.length - offset)
                if !old || row.flag == "-" {
                    mapping.append((NSRange(location: start, length: range.length - 1), range.location))
                }
                source += raw.substring(with: range)
                start += range.length
            }
            guard !mapping.isEmpty else { return }
            var first = 0
            for token in parse(source) {
                while first < mapping.count, NSMaxRange(mapping[first].input) <= token.range.location {
                    first += 1
                }
                for (input, output) in mapping.dropFirst(first) {
                    if input.location >= NSMaxRange(token.range) { break }
                    let overlap = NSIntersectionRange(input, token.range)
                    guard overlap.length > 0 else { continue }
                    let range = NSRange(
                        location: output + overlap.location - input.location, length: overlap.length)
                    result.append(Token(name: token.name, range: range))
                }
            }
        }
        for hunk in rows.split(whereSeparator: { $0.flag == "@" }) {
            if Task.isCancelled { return [] }
            if hunk.contains(where: { $0.flag == "-" }) { side(hunk, old: true) }
            side(hunk, old: false)
        }
        return result
    }
}
