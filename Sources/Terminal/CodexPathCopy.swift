import Foundation
import SwiftTerm

// Codex can acknowledge a server-local clipboard write without sending OSC 52.
// Only accept a new acknowledgement for the same fully displayed sidebar path.
struct CodexPathCopy {
    let path: String
    let changeCount: Int
    let deadline: ContinuousClock.Instant

    @MainActor
    init?(terminal: TerminalView, changeCount: @autoclosure () -> Int) {
        let footer = Self.footer(terminal)
        guard footer.contains("c copy path"), !footer.contains("Path copied"),
              let path = Self.path(terminal) else { return nil }
        self.path = path
        self.changeCount = changeCount()
        deadline = .now.advanced(by: .seconds(2))
    }

    @MainActor
    func confirmed(in terminal: TerminalView) -> Bool {
        Self.footer(terminal).contains("Path copied") && Self.path(terminal) == path
    }

    private static func sidebar(_ row: String) -> String? {
        guard let divider = row.lastIndex(of: "│") else { return nil }
        return row[row.index(after: divider)...].trimmingCharacters(in: .whitespaces)
    }

    @MainActor
    private static func footer(_ terminal: TerminalView) -> String {
        let end = terminal.terminalDimensions.rows
        return terminal.visibleRowsText(max(0, end - 5)..<end)
            .compactMap(sidebar).joined(separator: " ")
    }

    @MainActor
    private static func path(_ terminal: TerminalView) -> String? {
        let rows = terminal.visibleRowsText(0..<18).map(sidebar)
        guard let title = rows.prefix(5).firstIndex(where: {
            $0 == "No preview available for this file" || $0 == "File path"
        }), title + 2 < rows.count, rows[title + 1] == "",
            let end = rows[(title + 2)...].firstIndex(of: "") else { return nil }

        // Require a blank row after the path. Never guess a clipped filename
        // or reassemble a path across a missing divider.
        let parts = rows[(title + 2)..<end].compactMap { $0 }
        guard !parts.isEmpty, parts.count == end - title - 2,
              !parts.contains(where: { $0.contains("…") || $0.contains("...") }) else { return nil }
        let path: String
        if rows[title] == "File path" {
            path = parts.joined()
        } else {
            guard parts.count >= 2, !parts[0].contains("/"), parts[1].hasPrefix("in /"),
                  parts.last?.hasSuffix("/") == true else { return nil }
            path = String(parts.dropFirst().joined().dropFirst(3)) + parts[0]
        }
        guard path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return path
    }
}
