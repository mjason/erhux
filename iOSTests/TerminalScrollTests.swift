import XCTest
@testable import ErhuX

@MainActor
final class TerminalScrollTests: XCTestCase {
    private func attachedSession() -> TerminalSession {
        let session = TerminalSession(name: "scroll-test")
        session.state = .attached
        // Alternate screen with SGR mouse tracking, as used by Zellij.
        session.terminal.feed(text: "\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006hscrollable output")
        return session
    }

    private func assertScrolling(_ session: TerminalSession, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(session.selectingText, file: file, line: line)
        XCTAssertFalse(session.terminal.selectionActive, file: file, line: line)
        XCTAssertTrue(session.terminal.allowMouseReporting, file: file, line: line)
        // SwiftTerm reserves one finger for remote scrolling and two for local history.
        XCTAssertEqual(session.terminal.panGestureRecognizer.minimumNumberOfTouches, 2, file: file, line: line)
    }

    func testSPCConsumesSoftwareKeyboardAndBackspaceLocally() async throws {
        let session = attachedSession()
        // SwiftTerm dispatches the mouse-mode change from feed() to the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        assertScrolling(session)
        let target = try XCTUnwrap(NativeSPC(epoch: 1, tab: 2, pane: 0, paths: ["w", "wm", "wmj"]))
        var menu = NativeSPC.Menu(definition: target)
        var effect = NativeSPC.Menu.Effect.stay
        session.terminal.onSPCKey = { input in
            effect = menu.handle(input)
            return true
        }
        session.terminal.insertText("w")
        session.terminal.insertText("m")
        XCTAssertEqual(menu.page, "wm")
        session.terminal.deleteBackward()
        XCTAssertEqual(menu.page, "w")
        session.terminal.insertText("m")
        session.terminal.insertText("j")
        XCTAssertEqual(effect, .run("wmj"))
        assertScrolling(session)
    }

    func testSystemSelectionEndsOnSceneReturn() {
        let session = attachedSession()
        session.terminal.selectAll(nil)
        XCTAssertTrue(session.selectingText)
        XCTAssertTrue(session.terminal.selectionActive)
        XCTAssertFalse(session.terminal.allowMouseReporting)
        session.sceneActive(false)
        session.sceneActive(true)
        assertScrolling(session)
    }

    func testInputLeavesSelectionWithOrWithoutARange() {
        let session = attachedSession()
        session.copyOrSelect()
        XCTAssertFalse(session.terminal.allowMouseReporting)
        session.terminal.insertText("a")
        assertScrolling(session)
        session.terminal.selectAll(nil)
        session.terminal.deleteBackward()
        assertScrolling(session)
    }

    func testEmptyCopyAndTabChangeRestoreScrolling() {
        let session = attachedSession()
        session.copyOrSelect()
        session.copyOrSelect()
        assertScrolling(session)
        session.terminal.selectAll(nil)
        session.selectTab(2, epoch: 1)
        assertScrolling(session)
    }

    func testSwiftTermDismissingRangeEndsSelectionMode() async {
        let session = attachedSession()
        session.copyOrSelect()
        session.terminal.selectAll(nil)
        session.terminal.selectNone()
        for _ in 0..<20 where session.selectingText { await Task.yield() }
        assertScrolling(session)
    }
}
