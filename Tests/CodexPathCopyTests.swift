import XCTest
@testable import ErhuX

@MainActor
final class CodexPathCopyTests: XCTestCase {
    private let prompt = "esc close · c copy path · p show path"
    private let panel = [
        "No preview available for this file", "", "GB10-hardware.pdf",
        "in /home/mj/dev/config/llm/johnny-llm/benchmarks/", "gb10-report/", ""
    ]

    private func render(_ body: [String], footer: String, in view: MetalTerminalView) {
        view.feed(text: "\u{1b}[2J")
        for (row, line) in body.enumerated() {
            view.feed(text: "\u{1b}[\(row + 2);1H会话 │ \(line)")
        }
        view.feed(text: "\u{1b}[\(view.terminalDimensions.rows - 1);1H     │ \(footer)")
    }

    func testWrappedDirectoryRequiresNewConfirmationAndUnchangedFile() throws {
        let view = TerminalSession(name: "copy-test").terminal
        render(panel, footer: prompt, in: view)
        let pending = try XCTUnwrap(CodexPathCopy(terminal: view, changeCount: 1))
        XCTAssertEqual(pending.path, "/home/mj/dev/config/llm/johnny-llm/benchmarks/gb10-report/GB10-hardware.pdf")
        XCTAssertFalse(pending.confirmed(in: view))
        render(panel, footer: "Path copied", in: view)
        XCTAssertTrue(pending.confirmed(in: view))
        render(panel, footer: "c copy path · Path copied", in: view)
        XCTAssertNil(CodexPathCopy(terminal: view, changeCount: 1))
        var changed = panel
        changed[2] = "other.pdf"
        render(changed, footer: "Path copied", in: view)
        XCTAssertFalse(pending.confirmed(in: view))
    }

    func testPathPanelSupportsUnicodeAndRejectsIncompletePaths() {
        let view = TerminalSession(name: "copy-test").terminal
        render(["File path", "", "/home/我的文件/", "a b.pdf", ""], footer: prompt, in: view)
        XCTAssertEqual(CodexPathCopy(terminal: view, changeCount: 1)?.path, "/home/我的文件/a b.pdf")
        for lines in [Array(panel.dropLast()), ["File path", "", "/tmp/…pdf", ""],
                      ["File path", "", "relative.txt", ""], ["unrelated", "", "/etc/example", ""]] {
            render(lines, footer: prompt, in: view)
            XCTAssertNil(CodexPathCopy(terminal: view, changeCount: 1))
        }
        render(panel, footer: "ordinary text", in: view)
        XCTAssertNil(CodexPathCopy(terminal: view, changeCount: 1))
    }
}
