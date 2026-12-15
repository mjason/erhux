import Foundation

struct ReviewDiff {
    var display = ""
    var added = 0
    var removed = 0
    var hunks = [NSRange]()

    init(_ patch: String, untracked: Bool = false) {
        var left = 0
        var right = 0
        var offset = 0
        func header(_ value: String) {
            hunks.append(NSRange(location: offset, length: value.utf16.count))
            display += value + "\n"
            offset += value.utf16.count + 1
        }
        if untracked {
            header("@@ 新文件 @@")
            right = 1
        }
        let rows = patch.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n", omittingEmptySubsequences: false)
        for (i, row) in rows.enumerated() {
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
            if hunks.isEmpty || row.isEmpty && i == rows.count - 1 { continue }
            let flag = untracked ? "+" : String(row.prefix(1))
            if flag == "\\" { continue }
            let text = untracked ? row : row.dropFirst()
            func column(_ n: Int?) -> String {
                let s = n.map(String.init) ?? ""
                return String(repeating: " ", count: max(0, 5 - s.count)) + s
            }
            let prefix = column(flag == "+" ? nil : left) + column(flag == "-" ? nil : right) + " "
            let value = prefix + flag + " " + text + "\n"
            display += value
            offset += value.utf16.count
            if flag == "+" { added += 1 } else { left += 1 }
            if flag == "-" { removed += 1 } else { right += 1 }
        }
        if hunks.isEmpty { display = patch }
    }
}
