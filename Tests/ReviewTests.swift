import XCTest

@testable import ErhuX

final class ReviewTests: XCTestCase {
    func testRenameAndNonASCIIPaths() {
        let data = Data("M\0src/协议.swift\0R097\0old name\0新文件\0U\0x\ny\0".utf8)
        let result = ReviewStore.status(data)
        XCTAssertEqual(result.changes, ["src/协议.swift": "M", "新文件": "R", "x\ny": "U"])
        XCTAssertEqual(result.previous["新文件"], "old name")
        XCTAssertTrue(ReviewStore.status(Data()).changes.isEmpty)
    }

    func testDiffJumpOffsetsUseUTF16() {
        let text = "diff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -5,1 +5,2 @@\n-🙂\n+中文\n+👩‍💻\n@@ -10 +11 @@\n text\n"
        let result = ReviewDiff(text)
        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.hunks.count, 2)
        XCTAssertFalse(result.display.contains("diff --git"))
        XCTAssertTrue(result.display.contains("   10   11   text"))
        XCTAssertEqual((result.display as NSString).substring(with: result.hunks[1]), "@@ -10 +11 @@")
    }

    func testNewFileIsAllAdditions() {
        let result = ReviewDiff("one\n\n@@ literal\n", untracked: true)
        XCTAssertEqual(result.added, 3)
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.hunks.count, 1)
    }

    func testSwiftHighlightingUsesGrammar() {
        let result = ReviewSyntax.tokens("func add() { return }", swift: true)
        XCTAssertTrue(result.tokens.contains { $0.name == "keyword.function" })
    }

    @MainActor func testRefreshKeepsOnlyTheMatchingDocumentOnScreen() async {
        let store = ReviewStore(remote: ReviewRemote(profile: ServerProfile(), token: Data(), root: "/tmp"))
        store.cache.setObject(Data("hello".utf8) as NSData, forKey: "read:a.md")
        store.open("a.md", preferDiff: false)
        await store.pending?.value
        store.show(.source)
        XCTAssertFalse(store.refreshingDocument)
        await store.pending?.value
        let initial = store.revision
        store.show(.source)
        XCTAssertTrue(store.refreshingDocument)
        XCTAssertEqual(store.source, "hello")
        await store.pending?.value
        XCTAssertEqual(store.revision, initial)

        store.cache.setObject(Data("world".utf8) as NSData, forKey: "read:a.md")
        store.show(.source)
        await store.pending?.value
        XCTAssertNotEqual(store.revision, initial)
        XCTAssertEqual(store.source, "world")
        store.cache.setObject(Data("other".utf8) as NSData, forKey: "read:b.swift")
        store.open("b.swift", preferDiff: false)
        XCTAssertFalse(store.refreshingDocument)
        XCTAssertEqual(store.source, "")
        await store.pending?.value
        XCTAssertEqual(store.source, "other")
    }

    @MainActor func testReviewTree() {
        let model = ReviewStore(remote: ReviewRemote(profile: ServerProfile(), token: Data(), root: "/tmp"))
        model.onlyChanges = true
        model.changes = ["Sources/main.swift": "M", "README.md": "D"]
        model.directories = ["Sources"]
        XCTAssertEqual(model.visible.map(\.id), ["Sources", "Sources/main.swift", "README.md"])
        model.toggle("Sources")
        XCTAssertEqual(model.visible.map(\.id), ["Sources", "README.md"])
        model.file = "README.md"
        XCTAssertEqual(model.modes, [.diff])
    }
}

extension ReviewTests {
    func testNativeLineNumbersUseUTF16AndLogicalLineBreaks() {
        let index = ReviewLineIndex("a🙂\r\n甲\n\nβ\r")
        XCTAssertEqual(index.starts, [0, 5, 7, 8, 10])
        XCTAssertEqual(index.number(at: 3), 1)
        XCTAssertEqual(index.number(at: 5), 2)
        XCTAssertEqual(index.number(at: 10), 5)
        XCTAssertEqual(ReviewLineIndex("").number(at: 0), 1)
    }

    func testIncrementalLineNumbersMatchReindex() {
        for original in ["", "first\r\nsecond\r\nthird\nfourth\nfifth", "abc\rdef\n", "\n\n"] {
            let string = original as NSString
            for start in 0...string.length {
                for end in start...string.length {
                    for insertion in ["", "🙂", "\n", "\r", "xy\r\nzz"] {
                        let replaced = NSRange(location: start, length: end - start)
                        let result = string.replacingCharacters(in: replaced, with: insertion)
                        var index = ReviewLineIndex(original)
                        let edit = NSRange(location: start, length: insertion.utf16.count)
                        index.replace(in: result as NSString, edited: edit, delta: edit.length - replaced.length)
                        XCTAssertEqual(index.starts, ReviewLineIndex(result).starts)
                    }
                }
            }
        }
    }

    #if os(macOS)
        @MainActor func testNativeTextKitEditingAndJump() async throws {
            let store = ReviewStore(remote: ReviewRemote(profile: ServerProfile(), token: Data(), root: "/tmp"))
            store.file = "Sample.swift"
            store.source = "let value = 1\n// 终端🙂\n"
            let editor = ReviewEditor(store: store, jump: nil, jumpID: 0)
            let coordinator = editor.makeCoordinator()
            let pane = editor.makePane(coordinator)
            defer { coordinator.stop() }
            pane.frame = NSRect(x: 0, y: 0, width: 620, height: 320)
            let window = NSWindow(
                contentRect: pane.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = pane
            pane.layoutSubtreeIfNeeded()
            XCTAssertNotNil(pane.editor.textLayoutManager)
            XCTAssertFalse(pane.editor.isEditable)
            let target = (store.source as NSString).range(of: "终端🙂")
            ReviewEditor(store: store, jump: target, jumpID: 1).update(pane, coordinator)
            await coordinator.task?.value
            XCTAssertEqual(pane.selection, target)
            XCTAssertEqual(pane.storage?.string, store.source)
            XCTAssertFalse(pane.gutter.isHidden)
            store.draft = store.source
            store.editing = true
            editor.update(pane, coordinator)
            pane.editor.insertText("编辑", replacementRange: target)
            await coordinator.task?.value
            XCTAssertEqual(store.draft, "let value = 1\n// 编辑\n")
            XCTAssertNotNil(pane.editor.textLayoutManager)
            XCTAssertEqual(pane.gutter.lines.number(at: store.draft.utf16.count), 3)
            let undo = try XCTUnwrap(pane.editor.undoManager)
            XCTAssertTrue(undo.canUndo)
            undo.undo()
            XCTAssertEqual(store.draft, store.source)
            XCTAssertEqual(pane.storage?.string, store.source)
            store.saving = true
            editor.update(pane, coordinator)
            XCTAssertFalse(pane.editor.isEditable)
        }
    #endif
}
