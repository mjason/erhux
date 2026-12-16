import SwiftTreeSitter
import XCTest

@testable import ErhuX

final class ReviewTests: XCTestCase {
    func testIgnoredEntriesRemainVisibleAndOldListingsStillDecode() async throws {
        let data = Data("""
            [{"name":"keep.csv","dir":false},{"name":"out","dir":true,"ignored":true},
             {"name":"report.html","dir":false,"ignored":true}]
            """.utf8)
        let rows = try await ReviewStore.entries(data, folder: "中文")
        XCTAssertEqual(rows.map(\.id), ["中文/out", "中文/keep.csv", "中文/report.html"])
        XCTAssertEqual(rows.map(\.ignored), [true, false, true])
    }

    @MainActor func testFileIconsUseBundledGlyphsAndMatchSourceLanguages() throws {
        for file in ["ashare_daily.rb", "Foo.RB", "Gemfile", "Rakefile"] {
            XCTAssertEqual(ReviewFileIcon.file(file).glyph, "dev-ruby")
        }
        XCTAssertEqual(ReviewFileIcon.file("kernel.cu").glyph, ReviewFileIcon.code(.cuda).glyph)
        XCTAssertEqual(ReviewFileIcon.file("unknown.xyz").glyph, "cod-file")
        let files = ["Dockerfile", "Makefile", "package.json", "tsconfig.json", ".gitignore", "LICENSE",
                     ".env", "view.vue", "view.svelte", "a.ipynb", "a.png", "a.ico", "a.svg", "a.pdf",
                     "a.csv", "a.xml", "a.lock", "a.zip", "unknown.xyz"]
        let icons = ReviewLanguage.allCases.map(ReviewFileIcon.code) + files.map(ReviewFileIcon.file)
            + [ReviewFileIcon.folder(expanded: false), ReviewFileIcon.folder(expanded: true)]
        for icon in icons {
            let box = try XCTUnwrap(icon.outline, icon.glyph).boundingRect
            XCTAssertEqual(box.midX, 8, accuracy: 0.01, icon.glyph)
            XCTAssertEqual(box.midY, 8, accuracy: 0.01, icon.glyph)
            XCTAssertEqual(max(box.width, box.height), 16, accuracy: 0.01, icon.glyph)
        }
    }

    @MainActor func testReviewKeepsPaneDirectoryWhenResolvingRepositoryRoot() {
        let connection = ErhuConnection(
            profile: ServerProfile(), token: Data(),
            request: .terminal(name: "main", grid: TerminalGrid(columns: 100, rows: 40))
        ) { _ in }
        let remote = connection.reviewRemote(directory: "/project/src", client: "client-2")
        let store = ReviewStore(remote: remote)
        store.remote.root = "/project"
        XCTAssertEqual(store.initialDirectory, "/project/src")
        XCTAssertEqual(store.remote.client, "client-2")
        store.remote.client = "client-3"
        XCTAssertEqual(store.remote.root, "/project")
    }

    func testAbsoluteReviewPathsUseRemoteRootAndPreserveFileNames() {
        let project = ReviewStore.Project(root: "/home/mj/项目 A", branch: "main", git: true)
        XCTAssertEqual(project.absolutePath(for: ".gitignore"), "/home/mj/项目 A/.gitignore")
        XCTAssertEqual(project.absolutePath(for: "strategies"), "/home/mj/项目 A/strategies")
        XCTAssertEqual(project.absolutePath(for: "out/年度 收益_#1%.csv"), "/home/mj/项目 A/out/年度 收益_#1%.csv")
        let root = ReviewStore.Project(root: "/", branch: "", git: false)
        XCTAssertEqual(root.absolutePath(for: "srv/report.html"), "/srv/report.html")
    }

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

    func testSwiftHighlightingUsesGrammar() async {
        let result = await ReviewSyntax.parse("func add() { return }", file: "main.swift")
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
        @MainActor func testReadOnlyLineHighlightPreservesSelectionAndText() throws {
            let text = "first🙂\r\n\nlet value = 1\nlast"
            for diff in [false, true] {
                let pane = ReviewPane(diff: diff)
                pane.frame = NSRect(x: 0, y: 0, width: 480, height: 260)
                let window = NSWindow(
                    contentRect: pane.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = pane
                pane.editor.isEditable = false
                pane.editor.string = text
                pane.index(text)
                pane.layoutSubtreeIfNeeded()
                let layout = try XCTUnwrap(pane.editor.textLayoutManager)
                layout.textViewportLayoutController.layoutViewport()
                let copy = (text as NSString).range(of: "first")
                pane.editor.setSelectedRange(copy)
                var rows = [CGRect]()
                layout.enumerateTextLayoutFragments(from: nil) { fragment in
                    rows.append(fragment.layoutFragmentFrame)
                    return true
                }
                XCTAssertGreaterThanOrEqual(rows.count, 4)
                let origin = pane.editor.textContainerOrigin.y
                for (i, offset) in ReviewLineIndex(text).starts.enumerated() where rows.indices.contains(i) {
                    pane.gutter.highlight(at: origin + rows[i].midY)
                    XCTAssertEqual(pane.gutter.highlightedOffset, offset)
                }
                pane.gutter.highlight(at: pane.bounds.maxY - 1)
                XCTAssertNil(pane.gutter.highlightedOffset)
                XCTAssertEqual(pane.selection, copy)
                XCTAssertEqual(pane.storage?.string, text)
                XCTAssertFalse(pane.editor.isEditable)
            }
        }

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
            XCTAssertEqual(pane.gutter.highlightedOffset, target.location)
            XCTAssertEqual(pane.storage?.string, store.source)
            XCTAssertFalse(pane.gutter.isHidden)
            store.draft = store.source
            store.editing = true
            editor.update(pane, coordinator)
            XCTAssertNil(pane.gutter.highlightedOffset)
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

extension ReviewTests {
    func testAllBundledTreeSitterQueries() {
        for language in ReviewLanguage.allCases {
            do {
                let config = try language.configuration()
                let parser = SwiftTreeSitter.Parser()
                try parser.setLanguage(config.language)
                XCTAssertNotNil(config.queries[.highlights])
            } catch {
                XCTFail("Invalid grammar for \(language): \(error)")
            }
        }
    }

    func testLanguageSpecificTokens() async {
        let cases: [(String, String, [String: String])] = [
            (
                "lib/demo.py", "@dataclass\nclass Foo:\n    def run(x): return '🙂' # 中文",
                ["@dataclass": "function", "Foo": "constructor", "def": "keyword", "# 中文": "comment"]
            ),
            ("tool", "#!/usr/bin/env python3\nprint('hello')", ["print": "function.builtin"]),
            (
                "Gemfile", "source 'local'\nclass Job\n  def run\n  end\nend",
                ["Job": "constructor", "end": "keyword"]
            ),
            ("task.rb", "def run\n puts :ok\nend", ["run": "function.method", ":ok": "string.special.symbol"]),
            (
                "lib.rs", "#[derive(Debug)]\npub fn run(x: i32) { println!(\"hey\"); }",
                [
                    "#[derive(Debug)]": "attribute", "pub": "keyword", "i32": "type.builtin",
                    "println": "function.macro",
                ]
            ),
            (
                "main.c", "#include <stdio.h>\nint main(void) { return 0; }",
                ["#include": "keyword", "int": "type", "main": "function", "0": "number"]
            ),
            (
                "kernel.cu",
                "__global__ void run(float *a) { int i = blockIdx.x * blockDim.x + threadIdx.x; }\nrun<<<1, 32>>>(a);",
                [
                    "__global__": "keyword.modifier", "blockIdx": "constant.builtin",
                    "threadIdx": "constant.builtin", "<<<": "keyword.launch", ">>>": "keyword.launch",
                ]
            ),
            (
                "math.cuh", "__device__ float add(float a, float b) { return a + b; }",
                ["__device__": "keyword.modifier"]
            ),
            ("test.hpp", "template<typename T> class Point {};", ["template": "keyword"]),
            ("file.tsx", "function get(x: number) { return x; }", ["get": "function"]),
            ("test.go", "package main\nfunc main() {}", ["func": "keyword"]),
            ("out/.gitignore", "# 缓存\n**/out/\n!keep.csv\n*.log\n",
             ["# 缓存": "comment", "**": "attribute", "!": "keyword", "*.log": "property", "/": "type"]),
            ("site.json", "{\"value\":42}", ["42": "number"]),
            ("test.rb", "# 中文🙂\ndef launch; end", ["launch": "function.method"]),
        ]
        for (file, source, expected) in cases {
            let app = await ReviewSyntax.parse(source, file: file)
            for (word, name) in expected {
                let found = app.tokens.first { token in
                    token.name == name && (source as NSString).substring(with: token.range) == word
                }
                XCTAssertNotNil(found, "\(file): \(word) missing \(name) in \(app.tokens)")
                if let found { XCTAssertNotNil(ReviewSyntax.color(for: found)) }
            }
        }
    }

    func testSyntaxKeepsLanguageBoundariesAndSizeLimit() async {
        let cpp = await ReviewSyntax.parse("int threadIdx = 0;", file: "x.cpp")
        XCTAssertFalse(cpp.tokens.contains { $0.name == "constant.builtin" })
        let plain = await ReviewSyntax.parse("class def fn return", file: "notes.txt")
        XCTAssertTrue(plain.tokens.isEmpty)
        let large = await ReviewSyntax.parse(String(repeating: "def ", count: 75_000), file: "large.py")
        XCTAssertNil(large.range)
    }

    func testDiffSyntaxSeparatesVersionsAndHunks() async {
        let diff = ReviewDiff(
            "@@ -1,3 +1,2 @@\n-/* 中文🙂\n- old */\n+int n = 1;\n return n;\n@@ -9 +9 @@\n-int a;\n+float b;")
        let source = diff.display as NSString
        let app = await ReviewSyntax.parse(diff.display, file: "demo.c", diff: diff)
        let comments = app.tokens.filter { $0.name == "comment" }.map { source.substring(with: $0.range) }
        XCTAssertEqual(comments, ["/* 中文🙂", " old */"])
        XCTAssertTrue(app.tokens.contains { $0.name == "keyword" && source.substring(with: $0.range) == "return" })
        XCTAssertEqual(app.tokens.filter { $0.name == "type" }.count, 3)
        for token in app.tokens {
            let line = source.lineRange(for: token.range)
            XCTAssertGreaterThanOrEqual(token.range.location - line.location, 13)
        }
    }

    func testEditsUpdateFollowingMultilineTokens() async throws {
        let original = "message = 'ok'\nreturn 1\n# done\n"
        let before = await ReviewSyntax.parse(original, file: "demo.py")
        let changed = "message = '''ok'\nreturn 1\n'''\n# done\n"
        let result = await ReviewSyntax.parse(
            changed, file: "demo.py",
            previous: ReviewHighlight(length: original.utf16.count, tokens: before.tokens),
            edit: NSRange(location: 10, length: 2))
        let keyword = (changed as NSString).range(of: "return")
        XCTAssertTrue(NSLocationInRange(keyword.location, try XCTUnwrap(result.range)))
        XCTAssertTrue(
            result.tokens.contains { $0.name == "string" && NSLocationInRange(keyword.location, $0.range) })
    }
}

extension ReviewTests {
    func testIncrementalParsingMatchesFreshTreeAcrossUnicodeBoundaries() async {
        let grammar = ReviewGrammar()
        let prefix = "#" + String(repeating: "x", count: 4094)
        for source in [
            prefix + "🙂\nvalue = 1\n",
            prefix + "🙃\nvalue = 1\nreturn 2\n",
            "if True:\n    name = '中文'\n" + prefix + "🙂\nvalue = 3\n",
            "def run():\n    return 'e\u{301}'\n",
        ] {
            let incremental = await ReviewSyntax.parse(source, file: "test.py", grammar: grammar)
            let fresh = await ReviewSyntax.parse(source, file: "test.py")
            XCTAssertEqual(incremental, fresh)
            XCTAssertFalse(incremental.tokens.isEmpty)
        }
    }

    func testFencedCodeUsesNonOverlappingNativeStyles() async {
        let source = "@dataclass\nclass Record:\n    value = '🙂'\n"
        let runs = await ReviewSyntax.markdownRuns(source, language: .python)
        XCTAssertTrue(
            runs.contains { $0.name == "keyword" && (source as NSString).substring(with: $0.range) == "class" })
        for (left, right) in zip(runs, runs.dropFirst()) {
            XCTAssertLessThanOrEqual(NSMaxRange(left.range), right.range.location)
        }
    }
}

#if os(macOS)
    import WebKit

    extension ReviewTests {
        @MainActor func testHTMLReportReadsLocalDataByDefaultAndSupportsStaticPreview() async throws {
            let model = ReviewStore(remote: ReviewRemote(profile: ServerProfile(), token: Data(), root: "/tmp"))
            model.file = "out/策略 1/report.html"
            model.bytes = Data("""
                <!doctype html><body>static<script>
                document.body.dataset.state = 'started';
                Promise.all([fetch('/metrics.json').then(r => r.json()),
                             fetch('./月度收益.csv').then(r => r.text())])
                .then(([m, csv]) => document.body.dataset.state = m.title + csv)
                .catch(e => document.body.dataset.state = String(e));
                </script>
                """.utf8)
            for scripts in [true, false] {
                if !scripts { model.scriptsEnabled = false }
                let handler = ReviewPreview.Handler(store: model) { path in
                    XCTAssertTrue(scripts)
                    switch path {
                    case "out/策略 1/metrics.json": return Data(#"{"title":"收益"}"#.utf8)
                    case "out/策略 1/月度收益.csv": return Data("12".utf8)
                    case "out/策略 1/missing.js": throw ErhuError.invalidFrame
                    default: XCTFail("Unexpected path: \(path)"); throw ErhuError.invalidFrame
                    }
                }
                let web = handler.make()
                defer { handler.close(web) }
                var state = ""
                for _ in 0..<60 {
                    try await Task.sleep(for: .milliseconds(50))
                    guard !web.isLoading, web.url?.scheme == (scripts ? "http" : "review") else { continue }
                    state = try await web.evaluateJavaScript("document.body.dataset.state || 'static'") as? String ?? ""
                    if state != "started" { break }
                }
                XCTAssertEqual(state, scripts ? "收益12" : "static")
                if scripts {
                    XCTAssertEqual(web.url?.host, "127.0.0.1")
                    XCTAssertEqual(web.url?.path, "/report.html")
                    let cookie = try await web.evaluateJavaScript("document.cookie")
                    XCTAssertEqual(cookie as? String, "")
                    let status = try await web.callAsyncJavaScript(
                        "return (await fetch('/metrics.json', {method: 'HEAD'})).status",
                        arguments: [:], in: nil, contentWorld: .page)
                    XCTAssertEqual(status as? Int, 200)
                    let missing = try await web.callAsyncJavaScript(
                        "return (await fetch('../missing.js')).status",
                        arguments: [:], in: nil, contentWorld: .page)
                    XCTAssertEqual(missing as? Int, 404)
                }
            }
        }

        @MainActor func testMarkdownPreviewRendersTreeSitterColors() async throws {
            let model = ReviewStore(remote: ReviewRemote(profile: ServerProfile(), token: Data(), root: "/tmp"))
            model.file = "sample.md"
            let code = "def run(x):\n    return x < 3  # 🙂\n"
            model.bytes = Data(("```python\n" + code + "```\n").utf8)
            let handler = ReviewPreview.Handler(store: model)
            let web = handler.make()
            defer { handler.close(web) }
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(100))
                if let highlighted = try? await web.evaluateJavaScript(
                    "document.querySelector('code .syntax-keyword')?.textContent") as? String,
                    highlighted == "def"
                {
                    let displayed = try await web.evaluateJavaScript("document.querySelector('pre code').textContent")
                    XCTAssertEqual(displayed as? String, code)
                    return
                }
            }
            XCTFail("Markdown failed to render the Python fence")
        }
    }
#endif

@MainActor
final class ReviewTabTests: XCTestCase {
    private func workspace(_ files: [String]) -> ReviewStore {
        let store = ReviewStore(remote: ReviewRemote(profile: ServerProfile(), token: Data(), root: "/tmp"))
        for file in files {
            store.cache.setObject(Data(file.utf8) as NSData, forKey: ("read:" + file) as NSString)
        }
        return store
    }

    func testFileActionsValidateNamesAndKeepExtensionsOnConflict() throws {
        for name in ["", " ", ".", "..", ".GiT", "a/b", "/outside", "a\0b"] {
            XCTAssertFalse(ReviewNode.validName(name), name)
        }
        for name in ["a.rb", ".gitignore", "中文 文件", "1.2.3"] {
            XCTAssertTrue(ReviewNode.validName(name))
        }
        let file = ReviewNode(id: "lib/example.test.swift", dir: false)
        let duplicate = ReviewFileAction.duplicate(file)
        let first = duplicate.suggestedName(occupied: [])
        XCTAssertTrue(first.hasPrefix("example.test"))
        XCTAssertTrue(first.hasSuffix(".swift"))
        XCTAssertNotEqual(first, file.name)
        XCTAssertNotEqual(first, duplicate.suggestedName(occupied: [first]))
        XCTAssertEqual(duplicate.destination(first).id, "lib/" + first)
        XCTAssertEqual(ReviewFileAction.rename(file).suggestedName(occupied: []), file.name)
        let copy = ReviewFileAction.paste(.init(row: file, cut: false), into: "")
        XCTAssertEqual(copy.operation, "copy")
        XCTAssertEqual(copy.destination(file.name).id, file.name)
        let cut = ReviewFileAction.paste(.init(row: file, cut: true), into: "other")
        XCTAssertEqual(cut.operation, "move")
        XCTAssertEqual(cut.destination(file.name).id, "other/example.test.swift")
        XCTAssertTrue(ReviewFileAction.create(in: "", directory: true).destination("folder").dir)
    }

    func testNewPreviewableTextFileOpensForEditing() async {
        let store = workspace([])
        store.cache.setObject(NSData(), forKey: "read:empty.md")
        await store.openCreatedFile("empty.md")
        XCTAssertEqual(store.mode, .source)
        XCTAssertTrue(store.editing)
        XCTAssertFalse(store.hasDrafts)
    }

    func testMoveKeepsTabOrderDraftsAndClipboardInSync() async {
        let store = workspace(["src/a.swift", "src/sub/b.swift", "src2/a.swift"])
        store.open("src2/a.swift", preferDiff: false)
        await store.pending?.value
        store.open("src/a.swift", preferDiff: false)
        await store.pending?.value
        store.editing = true
        store.draft = "a draft"
        store.open("src/sub/b.swift", preferDiff: false)
        await store.pending?.value
        store.editing = true
        store.draft = "b draft"
        store.positions[store.file] = [.source: .init(y: 40, highlight: 3, selection: nil)]
        store.expanded = ["src", "src/sub", "src2"]
        store.clipboard = .init(row: .init(id: "src/sub", dir: true), cut: false)
        store.didMove(.init(id: "src", dir: true), to: "dst")
        XCTAssertEqual(store.tabs.map(\.path), ["src2/a.swift", "dst/a.swift", "dst/sub/b.swift"])
        XCTAssertEqual(store.expanded, ["dst", "dst/sub", "src2"])
        XCTAssertEqual(store.clipboard?.row.id, "dst/sub")
        XCTAssertEqual(store.file, "dst/sub/b.swift")
        XCTAssertEqual(store.positions[store.file]?[.source]?.highlight, 3)
        XCTAssertEqual(store.draft, "b draft")
        store.select(ReviewTab("dst/a.swift"))
        XCTAssertEqual(store.draft, "a draft")
        XCTAssertTrue(store.editing)
        store.didDelete(.init(id: "dst", dir: true))
        XCTAssertNil(store.clipboard)
    }

    func testClipboardRejectsNestedPasteAndCancelsCutInPlace() async {
        let store = workspace([])
        store.project = .init(root: "/tmp", branch: "", git: false)
        XCTAssertFalse(store.canManageFiles)
        store.project?.canManageFiles = true
        XCTAssertTrue(store.canManageFiles)
        let folder = ReviewNode(id: "src", dir: true)
        store.clipboard = .init(row: folder, cut: true)
        XCTAssertTrue(store.isCut(.init(id: "src/a", dir: false)))
        XCTAssertFalse(store.isCut(.init(id: "src2", dir: true)))
        await store.paste(into: "src/sub")
        XCTAssertNotNil(store.error)
        XCTAssertNotNil(store.clipboard)
        await store.paste(into: "")
        XCTAssertNil(store.clipboard)
        store.base = "last"
        XCTAssertFalse(store.canManageFiles)
    }

    func testDeletionRequiresServerSupportAndProtectsActiveAndBackgroundDrafts() async throws {
        let store = workspace(["src/main.swift", "readme.txt"])
        let folder = ReviewNode(id: "src", dir: true)
        let file = ReviewNode(id: "src/main.swift", dir: false)
        let old = Data(#"{"root":"/tmp","branch":"main","git":true}"#.utf8)
        store.project = try JSONDecoder().decode(ReviewStore.Project.self, from: old)
        XCTAssertNotNil(store.deletionError(for: file))
        store.project?.canDelete = true
        XCTAssertNil(store.deletionError(for: folder))
        for path in ["", ".", "../dir", "/tmp", ".Git/index", "src//lib"] {
            XCTAssertNotNil(store.deletionError(for: ReviewNode(id: path, dir: true)))
        }
        store.base = "last"
        XCTAssertNotNil(store.deletionError(for: file))
        store.base = "HEAD"
        store.open(file.id, preferDiff: false)
        await store.pending?.value
        store.editing = true
        store.draft = "uncommitted"
        XCTAssertNotNil(store.deletionError(for: file))
        XCTAssertNotNil(store.deletionError(for: folder))
        store.open("readme.txt", preferDiff: false)
        await store.pending?.value
        XCTAssertNotNil(store.deletionError(for: folder))
        XCTAssertNil(store.deletionError(for: ReviewNode(id: "readme.txt", dir: false)))
        await store.delete(folder)
        XCTAssertNotNil(store.error)
        store.select(ReviewTab(file.id))
        XCTAssertEqual(store.draft, "uncommitted")
    }

    func testFolderDeletionPrunesOnlyDescendantsAndRestoresNeighborDraft() async {
        let paths = ["src/main.swift", "src/sub/test.swift", "src2/other.swift"]
        let store = workspace(paths)
        let folder = ReviewNode(id: "src", dir: true)
        store.children = ["": [folder, ReviewNode(id: "src2", dir: true)], "src": [], "src/sub": [], "src2": []]
        store.expanded = ["src", "src/sub", "src2"]
        store.collapsed = store.expanded
        for path in paths {
            store.open(path, preferDiff: false)
            await store.pending?.value
        }
        store.editing = true
        store.draft = "keep this"
        store.select(ReviewTab(paths[0]))
        await store.pending?.value
        store.didDelete(folder)
        XCTAssertEqual(store.tabs, [ReviewTab(paths[2])])
        XCTAssertEqual(store.currentTab, ReviewTab(paths[2]))
        XCTAssertEqual(store.draft, "keep this")
        XCTAssertTrue(store.editing)
        XCTAssertEqual(store.expanded, ["src2"])
        XCTAssertEqual(store.collapsed, ["src2"])
        XCTAssertEqual(Set(store.children.keys), ["", "src2"])
        XCTAssertEqual(store.children[""]?.map(\.id), ["src2"])
        XCTAssertNil(store.cache.object(forKey: "read:src/main.swift"))
    }

    func testFileDeletionLeavesDevelopmentPreviewWithSameNameOpen() {
        let store = workspace(["localhost:5173"])
        store.dev(5173)
        store.open("localhost:5173", preferDiff: false)
        store.didDelete(ReviewNode(id: "localhost:5173", dir: false))
        XCTAssertEqual(store.tabs, [ReviewTab(port: 5173)])
        XCTAssertEqual(store.currentTab, ReviewTab(port: 5173))
    }

    func testHTMLScriptSettingIsScopedToTheOpenTab() async {
        let files = ["out/report.html", "other.HTM", "chart.svg", "notes.md"]
        let store = workspace(files)
        store.open(files[0], preferDiff: false)
        await store.pending?.value
        XCTAssertEqual(store.mode, .preview)
        XCTAssertTrue(store.scriptsEnabled)
        store.scriptsEnabled = false
        store.open(files[1], preferDiff: false)
        XCTAssertTrue(store.scriptsEnabled)
        store.select(ReviewTab(files[0]))
        XCTAssertFalse(store.scriptsEnabled)
        store.close([ReviewTab(files[0])])
        store.open(files[0], preferDiff: false)
        XCTAssertTrue(store.scriptsEnabled)
        store.open(files[2], preferDiff: false)
        XCTAssertFalse(store.scriptsEnabled)
        store.scriptsEnabled = true
        store.open(files[3], preferDiff: false)
        XCTAssertFalse(store.scriptsEnabled)
        store.select(ReviewTab(files[2]))
        XCTAssertFalse(store.scriptsEnabled)
        store.dev(5173)
        XCTAssertFalse(store.scriptsEnabled)
    }

    func testOpenSwitchAndCloseInOrder() async {
        let files = ["a.rb", "b.py", "c.rs"]
        let tabs = files.map(ReviewTab.init)
        let store = workspace(files)
        for file in files + ["b.py"] { store.open(file, preferDiff: false) }
        await store.pending?.value
        XCTAssertEqual(store.tabs, tabs)
        XCTAssertEqual(store.source, "b.py")
        store.close([tabs[1]])
        await store.pending?.value
        XCTAssertEqual(store.source, "c.rs")
        store.close([tabs[2]])
        await store.pending?.value
        XCTAssertEqual(store.source, "a.rb")
        store.close([tabs[0]])
        XCTAssertTrue(store.tabs.isEmpty)
        XCTAssertNil(store.currentTab)
        XCTAssertTrue(store.source.isEmpty)
        XCTAssertFalse(store.loading)
    }

    func testInterruptedLoadCannotReopenClosedTab() async {
        let store = workspace(["one.py", "two.py"])
        store.open("one.py", preferDiff: false)
        let first = store.pending
        store.open("two.py", preferDiff: false)
        let second = store.pending
        store.close(Set(store.tabs))
        await first?.value
        await second?.value
        XCTAssertTrue(store.source.isEmpty)
        XCTAssertNil(store.currentTab)
        XCTAssertFalse(store.readFailed)
    }

    func testDraftsRetainOriginalsAndCannotBeSilentlyClosed() async {
        let tabs = [ReviewTab("one.py"), ReviewTab("two.py")]
        let store = workspace(tabs.map(\.path))
        for tab in tabs {
            store.open(tab.path, preferDiff: false)
            await store.pending?.value
            store.editing = true
            store.draft = "edited " + tab.path
        }
        XCTAssertTrue(tabs.allSatisfy(store.isDirty))
        store.cache.removeAllObjects()
        store.select(tabs[0])
        XCTAssertEqual(store.bytes, Data("one.py".utf8))
        XCTAssertEqual(store.source, "one.py")
        XCTAssertEqual(store.draft, "edited one.py")
        XCTAssertTrue(store.editing)
        store.close(Set(tabs))
        XCTAssertEqual(store.tabs, tabs)
        store.close([tabs[0]], discardingDrafts: true)
        XCTAssertEqual(store.draft, "edited two.py")
        store.saving = true
        store.open("one.py", preferDiff: false)
        store.close([tabs[1]], discardingDrafts: true)
        XCTAssertEqual(store.tabs, [tabs[1]])
        store.saving = false
        store.close([tabs[1]], discardingDrafts: true)
        XCTAssertFalse(store.hasDrafts)
    }

    func testModesAndDevelopmentPreviewAreIndependent() async {
        let store = workspace(["a.md", "b.rb"])
        store.changes["b.rb"] = "U"
        store.open("a.md", preferDiff: false)
        XCTAssertEqual(store.mode, .preview)
        store.show(.source)
        await store.pending?.value
        store.open("b.rb", preferDiff: true)
        await store.pending?.value
        store.dev(5173)
        XCTAssertEqual(store.mode, .preview)
        store.select(ReviewTab("b.rb"))
        await store.pending?.value
        XCTAssertEqual(store.mode, .diff)
        store.select(ReviewTab("a.md"))
        await store.pending?.value
        XCTAssertEqual(store.mode, .source)
        XCTAssertEqual(store.source, "a.md")
        store.select(ReviewTab(port: 5173))
        XCTAssertEqual(store.port, 5173)
        store.close([ReviewTab("b.rb")])
        XCTAssertEqual(store.port, 5173)
    }

    func testDuplicateNamesShowDistinctDirectories() {
        let tabs = ["a/src/main.rs", "b/src/main.rs", "main.rs", "unique.md"].map(ReviewTab.init)
        XCTAssertEqual(tabs.map { $0.qualifier(among: tabs) }, ["a/src", "b/src", "./", nil])
    }

    #if os(macOS)
    func testFileShortcutsUseTheCurrentReviewWindow() {
        let tabs = ["a.rb", "b.py", "c.rs"].map(ReviewTab.init)
        let context = ReviewTabContext(tabs: tabs, current: tabs[0], select: { _ in })
        XCTAssertEqual(context.tab(for: .previous), tabs[2])
        XCTAssertEqual(context.tab(for: .next), tabs[1])
        XCTAssertEqual(context.tab(for: .number(2)), tabs[1])
        XCTAssertNil(context.tab(for: .number(4)))
    }

    func testHighlightIsRestoredPerFileAndClearedOnClose() async {
        let store = workspace(["one.py", "two.py"])
        let editor = ReviewEditor(store: store, jump: nil, jumpID: 0)
        store.open("one.py", preferDiff: false)
        await store.pending?.value
        let first = editor.makeCoordinator()
        let pane = editor.makePane(first)
        pane.gutter.highlightedOffset = 2
        store.open("two.py", preferDiff: false)
        first.stop()
        await store.pending?.value
        let second = editor.makeCoordinator()
        let other = editor.makePane(second)
        await second.task?.value
        XCTAssertNil(other.gutter.highlightedOffset)
        store.select(ReviewTab("one.py"))
        second.stop()
        await store.pending?.value
        let restored = editor.makeCoordinator()
        let view = editor.makePane(restored)
        await restored.task?.value
        XCTAssertEqual(view.gutter.highlightedOffset, 2)
        store.close(Set(store.tabs))
        restored.stop()
        XCTAssertTrue(store.positions.isEmpty)
    }
    #endif
}
