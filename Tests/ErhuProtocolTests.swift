import XCTest
import Network
#if os(macOS)
import AppKit
#endif
@testable import ErhuX

final class ErhuProtocolTests: XCTestCase {
    func testSuspendedConnectionWaitsForActiveSceneAndHandlesDelayedFailures() {
        var resume = TerminalResume()
        let now = ContinuousClock.now
        XCTAssertFalse(resume.canRecover(ErhuError.timeout, now: now))
        resume.setActive(false, now: now)
        XCTAssertTrue(resume.canRecover(ErhuError.disconnected))
        XCTAssertNil(resume.nextDelay)
        resume.setActive(true, now: now)
        XCTAssertEqual(resume.nextDelay, 0)
        XCTAssertTrue(resume.canRecover(NWError.posix(.ECONNRESET), now: now + .seconds(31)))
        XCTAssertFalse(resume.canRecover(ErhuError.timeout, now: now + .seconds(41)))
    }

    func testResumeBackoffOnlyCountsStartedAttempts() {
        var resume = TerminalResume()
        for delay in [0, 1, 2, 4, 8] {
            resume.setActive(false)
            XCTAssertNil(resume.nextDelay)
            resume.setActive(true)
            XCTAssertTrue(resume.canRecover(ErhuError.nativeStatusLost))
            XCTAssertEqual(resume.nextDelay, delay)
            resume.startedAttempt()
        }
        XCTAssertFalse(resume.canRecover(ErhuError.timeout))
        XCTAssertNil(resume.nextDelay)
        resume.reset()
        XCTAssertFalse(resume.canRecover(ErhuError.disconnected))
        XCTAssertEqual(resume.nextDelay, 0)
    }

    func testResumeNeverReattachesAfterTakeoverOrAuthenticationFailure() {
        var resume = TerminalResume()
        resume.setActive(false)
        XCTAssertFalse(resume.canRecover(ErhuError.takenOver))
        XCTAssertFalse(resume.canRecover(ErhuError.sessionBusy))
        XCTAssertFalse(resume.canRecover(ErhuError.resumeExpired))
        XCTAssertFalse(resume.canRecover(ErhuError.server("attach rejected")))
        XCTAssertFalse(resume.canRecover(ErhuError.invalidFrame))
        XCTAssertFalse(resume.canRecover(NWError.tls(-9807)))
    }

    func testConditionalResumeIsDistinctFromManualAttach() throws {
        let token = Data(repeating: 42, count: 32)
        let grid = TerminalGrid(columns: 80, rows: 24)
        let id = Data(0..<16)
        let normal = ErhuFrame.attach(token: token, size: grid, name: "work")
        let request = ErhuFrame.attach(token: token, size: grid, name: "work",
                                       capabilities: [.nativeStatus, .sessionResume], resumeID: id)
        XCTAssertEqual(request.kind.rawValue, 33)
        XCTAssertEqual(request.payload, Data([0, 0, 0, 5]) + id + normal.payload)
        let name = Data("client-7".utf8)
        let ready = ErhuFrame(kind: .readyWithCapabilities, payload: Data([0, 0, 0, 5]) + id + name)
        let fields = try ready.readyFields()
        XCTAssertEqual(fields.resumeID, id)
        XCTAssertEqual(fields.name, name)
        let legacy = ErhuFrame(kind: .readyWithCapabilities, payload: Data([0, 0, 0, 1]) + name)
        XCTAssertNil(try legacy.readyFields().resumeID)
        XCTAssertEqual(try legacy.readyFields().name, name)
        XCTAssertThrowsError(try ErhuFrame(kind: .readyWithCapabilities, payload: Data([0, 0, 0, 4]) + id).readyFields())
    }

    func testSceneResumeStateContainsOnlyWindowIdentifiers() throws {
        let window = TerminalResume.Window(serverID: UUID(), session: "build", tab: 3,
                                           resumeID: Data(repeating: 7, count: 16))
        let data = try JSONEncoder().encode(window)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["serverID", "session", "tab", "resumeID"])
        XCTAssertEqual(try JSONDecoder().decode(TerminalResume.Window.self, from: data), window)
    }

    func testDecoderHandlesEverySplitBetweenTwoFrames() throws {
        let first = ErhuFrame(kind: .output, payload: Data([0, 127, 255]))
        let second = ErhuFrame(kind: .detach)
        let bytes = first.encoded + second.encoded
        for split in 0...bytes.count {
            var decoder = ErhuFrame.Decoder()
            let prefix = try decoder.append(bytes.prefix(split))
            let suffix = try decoder.append(bytes.suffix(from: split))
            XCTAssertEqual((prefix + suffix).map(\.encoded), [first.encoded, second.encoded])
            XCTAssertFalse(decoder.hasRemainder)
        }
    }

    func testClipboardRequestsPreserveTheTwoWireFormats() throws {
        let token = Data(repeating: 42, count: 32)
        let screenshot = try ClipboardUpload.screenshot(Data([1])).request(token: token)
        XCTAssertEqual(screenshot.kind.rawValue, 25)
        XCTAssertEqual(screenshot.payload, token)
        let name = "报告 draft.pdf"
        let file = try ClipboardUpload.file(URL(fileURLWithPath: "/tmp/" + name)).request(token: token)
        XCTAssertEqual(file.kind.rawValue, 26)
        XCTAssertEqual(file.payload, token + Data(name.utf8))
    }

    func testSPCWireTargetAndOptionalDefinition() throws {
        let json = #"{"epoch":"8","revision":"1","session":"main","activeTabId":"9","barRow":null,"part":0,"parts":1,"tabs":[{"id":"9","title":"Tab"}],"spcPane":10,"spc":["n","w","wm","wmh"]}"#
        var assembler = NativeStatusSnapshot.Assembler()
        let snapshot = try XCTUnwrap(assembler.append(Data(json.utf8)))
        let target = try XCTUnwrap(snapshot.spc)
        XCTAssertEqual(target.pane, 10)
        let frame = ErhuFrame.spcAction(requestID: 7, target: target, path: "wmh")
        XCTAssertEqual(frame.kind.rawValue, 34)
        XCTAssertEqual(Array(frame.payload), [0,0,0,7, 0,0,0,0,0,0,0,8, 0,0,0,0,0,0,0,9, 0,0,0,10, 119,109,104])
        for paths in [[], ["n","n"], ["wmh"], ["w"], ["w","wm"], ["unknown"]] {
            XCTAssertNil(NativeSPC(epoch: 8, tab: 9, pane: 10, paths: paths))
        }
        XCTAssertNil(NativeSPC(epoch: 8, tab: 9, pane: nil, paths: ["n"]))
        XCTAssertNil(NativeSPC(epoch: 8, tab: nil, pane: 10, paths: ["n"]))
    }

    func testSPCKeyboardPathsAndLocalNavigation() throws {
        let paths = ["s","v","p","t","n","c","w","e","/","m","wm","wr","wf","wa","wx",
                     "wmh","wmj","wmk","wml","wrg","wrs","en","es","em","ed","et"]
        let target = try XCTUnwrap(NativeSPC(epoch: 1, tab: 2, pane: 0, paths: paths))
        for leaf in paths where !target.hasChildren(leaf) {
            var menu = NativeSPC.Menu(definition: target)
            for key in leaf.dropLast() { XCTAssertEqual(menu.handle(String(key)), .stay) }
            XCTAssertEqual(menu.handle(String(leaf.suffix(1))), .run(leaf))
        }
        var menu = NativeSPC.Menu(definition: target)
        menu.highlight("w")
        XCTAssertEqual(menu.handle("\u{1b}[C"), .stay)
        XCTAssertEqual(menu.page, "w")
        XCTAssertEqual(menu.handle("j"), .stay)
        XCTAssertEqual(menu.handle("\r"), .stay)
        XCTAssertEqual(menu.page, "wr")
        XCTAssertEqual(menu.handle("\u{7f}"), .stay)
        XCTAssertEqual(menu.rows[menu.selection].id, "wr")
        XCTAssertEqual(menu.handle("\u{1b}[D"), .stay)
        XCTAssertEqual(menu.rows[menu.selection].id, "w")
        XCTAssertEqual(menu.handle("unknown"), .stay)
        XCTAssertEqual(menu.handle(" "), .close)
        XCTAssertEqual(menu.handle("\u{04}"), .close)
        XCTAssertEqual(menu.handle("\u{1b}"), .close)
    }

    func testExternalStatusRequiresBothAcknowledgedBits() throws {
        for (mask, expected) in [(0x00, false), (0x20, false), (0x01, false), (0x21, true), (0x3B, true)] {
            let ready = ErhuFrame(kind: .readyWithCapabilities, payload: Data([0, 0, 0, UInt8(mask), 65]))
            XCTAssertEqual(try ready.readyFields().enabled.usesExternalStatus, expected)
        }
    }

    func testNativeStatusHandshakeAndSelectionWireFormats() {
        let token = Data(repeating: 42, count: 32)
        let grid = TerminalGrid(columns: 100, rows: 40)
        let legacy = ErhuFrame.attach(token: token, size: grid, name: "main")
        let attach = ErhuFrame.attach(token: token, size: grid, name: "main", capabilities: [.nativeUI, .inputMethod])
        XCTAssertEqual(attach.kind.rawValue, 27)
        XCTAssertEqual(attach.payload, Data([0, 0, 0, 0xFB]) + legacy.payload)

        let id = Data(0..<16)
        let resume = ErhuFrame.attach(token: token, size: grid, name: "main",
                                      capabilities: [.nativeUI, .sessionResume], resumeID: id)
        XCTAssertEqual(resume.kind, .resume)
        XCTAssertEqual(resume.payload, Data([0, 0, 0, 0xFD]) + id + legacy.payload)
        XCTAssertEqual(grid.encoded, Data([0, 100, 0, 40]))
        XCTAssertEqual(ErhuFrame.takeover(id: 42, grid: grid).payload, Data([0, 0, 0, 42]) + grid.encoded)

        let move = TerminalTabAction.move(anchor: 9, after: true).frame(requestID: 42, epoch: 1, tab: 3)
        XCTAssertEqual(move?.kind.rawValue, 37)
        XCTAssertEqual(move?.payload, ErhuFrame.selectTab(requestID: 42, epoch: 1, tabID: 3).payload + Data([0,0,0,0,0,0,0,9,1]))
        XCTAssertNil(TerminalTabAction.rename("a\nb").frame(requestID: 42, epoch: 1, tab: 3))
        XCTAssertNil(TerminalTabAction.move(anchor: 3, after: false).frame(requestID: 42, epoch: 1, tab: 3))
        let selection = ErhuFrame.selectTab(requestID: 42, epoch: 1, tabID: 3)
        XCTAssertEqual(selection.encoded, Data([
            30, 0, 0, 0, 20, 0, 0, 0, 42,
            0, 0, 0, 0, 0, 0, 0, 1,
            0, 0, 0, 0, 0, 0, 0, 3
        ]))
    }

    func testNativeStatusPublishesCompleteSnapshotsAndResetsRevisionAtNewEpoch() throws {
        var assembler = NativeStatusSnapshot.Assembler()
        let first = Data(#"{"epoch":"1","revision":"10","part":0,"parts":2,"session":"main","barRow":null,"activeTabId":"8","tabs":[{"id":"3","title":"终端"}]}"#.utf8)
        let second = Data(#"{"epoch":"1","revision":"10","part":1,"parts":2,"session":"main","barRow":null,"activeTabId":"8","tabs":[{"id":"8","title":"日志"}]}"#.utf8)
        let older = Data(#"{"epoch":"1","revision":"9","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":null,"tabs":[]}"#.utf8)
        let switching = Data(#"{"epoch":"2","revision":"1","part":0,"parts":1,"session":"","barRow":null,"activeTabId":null,"tabs":[]}"#.utf8)

        XCTAssertNil(try assembler.append(first))
        XCTAssertNil(try assembler.append(older))
        let snapshot = try XCTUnwrap(assembler.append(second))
        XCTAssertEqual(snapshot.tabs.map(\.id), [3, 8])
        XCTAssertEqual(snapshot.activeTabID, 8)
        XCTAssertTrue(snapshot.hasTabs)
        XCTAssertNil(try assembler.append(older))

        let transition = try XCTUnwrap(assembler.append(switching))
        XCTAssertEqual(transition.version.epoch, 2)
        XCTAssertFalse(transition.hasTabs)
        XCTAssertTrue(transition.tabs.isEmpty)
        XCTAssertNil(try assembler.append(second))
    }

    func testNativeStatusRejectsMissingFirstPart() {
        var assembler = NativeStatusSnapshot.Assembler()
        let second = Data(#"{"epoch":"1","revision":"1","part":1,"parts":2,"session":"main","barRow":null,"activeTabId":null,"tabs":[]}"#.utf8)
        XCTAssertThrowsError(try assembler.append(second))
    }

    func testNativeStatusReadsHostMetricsAndProgramActivity() throws {
        var assembler = NativeStatusSnapshot.Assembler()
        let payload = Data(#"{"epoch":"1","revision":"1","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"1","metrics":"CPU 17% · RAM 4/16G · GPU 9%","tabs":[{"id":"1","title":"Agent","activity":{"state":"working","app":"Co\u202Edex","progress":45}},{"id":"2","title":"Shell"},{"id":"3","title":"Future","activity":{"state":"queued","progress":101}}]}"#.utf8)
        let snapshot = try XCTUnwrap(assembler.append(payload))
        let tabs = snapshot.tabs

        XCTAssertEqual(snapshot.metrics, "CPU 17% · RAM 4/16G · GPU 9%")

        XCTAssertEqual(tabs[0].activity?.state, .working)
        XCTAssertEqual(tabs[0].activity?.app, "Codex")
        XCTAssertEqual(tabs[0].activity?.progress, 45)
        XCTAssertNil(tabs[0].activity?.kind)
        XCTAssertNil(tabs[0].activity?.message)
        XCTAssertNil(tabs[1].activity)
        XCTAssertNil(tabs[2].activity?.state)
        XCTAssertNil(tabs[2].activity?.progress)
    }

    func testActivityBlockedKindAndWebAwarenessFormatting() throws {
        var assembler = NativeStatusSnapshot.Assembler()
        let payload = Data(#"{"epoch":"1","revision":"2","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"1","tabs":[{"id":"1","title":"Agent","activity":{"state":"blocked","app":"claude","kind":"permission","message":"approve Write: src/main.rs"}}]}"#.utf8)
        let snapshot = try XCTUnwrap(assembler.append(payload))
        XCTAssertEqual(snapshot.tabs[0].activity?.state, .blocked)
        XCTAssertEqual(snapshot.tabs[0].activity?.kind, .permission)
        XCTAssertEqual(snapshot.tabs[0].activity?.message, "approve Write: src/main.rs")

        let portJSON = Data(#"[{"port":5173,"pid":42,"process":"node","cwd":"/app","inWorkspace":true,"allowed":true}]"#.utf8)
        let ports = try JSONDecoder().decode([ReviewRemote.DetectedPort].self, from: portJSON)
        XCTAssertEqual(ports.first?.port, 5173)
        XCTAssertEqual(ports.first?.inWorkspace, true)

        let watchJSON = Data(#"{"files":true,"git":true,"overflow":false,"paths":["src/App.tsx"]}"#.utf8)
        let watch = try JSONDecoder().decode(WorkspaceWatchEvent.self, from: watchJSON)
        XCTAssertTrue(watch.files)
        XCTAssertEqual(watch.paths, ["src/App.tsx"])

        let note = WebDesignAnnotation(
            url: "http://127.0.0.1:5173/", label: "button", selector: "button.primary",
            textSnippet: "Submit", sourceHint: "src/App.tsx:42", note: "Align with right edge"
        )
        let formatted = WebAwarenessKit.formatForTerminal(annotations: [note])
        XCTAssertTrue(formatted.contains("button.primary"))
        XCTAssertTrue(formatted.contains("src/App.tsx:42"))
        XCTAssertTrue(formatted.contains("Align with right edge"))
    }

    func testTerminalLinkResolverHandlesTildePathsCJKLinesAndWebURLs() throws {
        // CJK prefix + `~/...` path (matching terminal bullet lists)
        let cjkLine = "  • 文件：~/dev/erhux/Sources/Transport/ErhuNativeStatus.swift:42（解码）"
        // Display columns: "  • " (4) + "文件：" (6) = col 10 starts `~`
        let hit = TerminalLinkResolver.hitTest(line: cjkLine, column: 15)
        XCTAssertEqual(hit, .remotePath(raw: "~/dev/erhux/Sources/Transport/ErhuNativeStatus.swift", line: 42, endLine: nil))

        // OSC 8 file URL with line range
        let fileTarget = TerminalLinkResolver.parseLink("file:///home/mj/dev/erhux/Sources/App.swift#L10-L20")
        XCTAssertEqual(fileTarget, .remotePath(raw: "/home/mj/dev/erhux/Sources/App.swift", line: 10, endLine: 20))

        // Remote localhost URL routes to localPort tunnel
        let localTarget = TerminalLinkResolver.hitTest(line: "  ➜ Local: http://localhost:5173/dashboard?tab=1", column: 20)
        if case .localPort(let port, let path, _) = localTarget {
            XCTAssertEqual(port, 5173)
            XCTAssertEqual(path, "/dashboard?tab=1")
        } else {
            XCTFail("Expected .localPort, got \(String(describing: localTarget))")
        }

        // External web URL & balanced parentheses
        let webTarget = TerminalLinkResolver.hitTest(line: "See https://github.com/mjason/erhux.", column: 10)
        XCTAssertEqual(webTarget, .web(URL(string: "https://github.com/mjason/erhux")!))
        let wikiTarget = TerminalLinkResolver.hitTest(line: "(https://en.wikipedia.org/wiki/Rust_(programming_language))", column: 10)
        XCTAssertEqual(wikiTarget, .web(URL(string: "https://en.wikipedia.org/wiki/Rust_(programming_language)")!))

        // Unicode/Chinese directory path
        let cnPath = TerminalLinkResolver.hitTest(line: "打开 ~/dev/日常/notes.md:12", column: 10)
        XCTAssertEqual(cnPath, .remotePath(raw: "~/dev/日常/notes.md", line: 12, endLine: nil))
    }

    func testNativeStatusUpdatesProcessNamesWithoutRenamingTabs() throws {
        var assembler = NativeStatusSnapshot.Assembler()
        let launched = Data(#"{"epoch":"1","revision":"1","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"1","tabs":[{"id":"1","title":"Tab #8","processName":"codex"},{"id":"2","title":"编辑","processName":"nvim"},{"id":"3","title":""}]}"#.utf8)
        let running = try XCTUnwrap(assembler.append(launched))
        XCTAssertEqual(running.tabs.map(\.title), ["Tab #8", "编辑", ""])
        XCTAssertEqual(running.tabs.enumerated().map { $0.element.displayTitle(at: $0.offset) }, ["codex", "编辑", "Tab #3"])
        XCTAssertEqual(running.tabs[1].processName, "nvim")
        XCTAssertEqual(TerminalProcessIcon(processName: running.tabs[0].processName), .symbol("sparkles"))

        let exited = Data(#"{"epoch":"1","revision":"2","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"1","tabs":[{"id":"1","title":"Tab #8","processName":"zsh"},{"id":"2","title":"编辑","processName":null}]}"#.utf8)
        let idle = try XCTUnwrap(assembler.append(exited))
        XCTAssertEqual(idle.tabs.map(\.id), [1, 2])
        XCTAssertEqual(idle.tabs[0].displayTitle(at: 0), "Tab #8")
        XCTAssertEqual(TerminalProcessIcon(processName: idle.tabs[0].processName), .symbol("terminal"))
        XCTAssertNil(idle.tabs[1].processName)
        XCTAssertEqual(idle.tabs[1].displayTitle(at: 1), "编辑")
    }

    func testTabDirectoriesDisambiguateProjectsAndPreserveNamedTabs() throws {
        let payload = Data(#"""
        {"epoch":"1","revision":"1","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"1","tabs":[
          {"id":"1","title":"Tab #1","processName":"agy","cwd":"/home/mj/a/api"},
          {"id":"2","title":"","processName":"agy","cwd":"/home/mj/b/api"},
          {"id":"3","title":"自定义","cwd":"/home/mj/erhu"},
          {"id":"4","title":"","processName":"codex"},
          {"id":"5","title":"","cwd":"/home/mj/项目"},
          {"id":"6","title":"","cwd":"/"}
        ]}
        """#.utf8)
        var assembler = NativeStatusSnapshot.Assembler()
        let snapshot = try XCTUnwrap(assembler.append(payload))
        XCTAssertEqual(snapshot.tabs.indices.map(snapshot.tabTitle(at:)),
                       ["a/api", "b/api", "自定义", "codex", "项目", "/"])
        XCTAssertEqual(snapshot.tabs[2].cwd, "/home/mj/erhu")
        XCTAssertEqual(snapshot.activeDirectory, "/home/mj/a/api")

        let switched = Data(#"""
        {"epoch":"1","revision":"2","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"3","tabs":[
          {"id":"1","title":"Tab #1","cwd":"/home/mj/a/api"},
          {"id":"3","title":"自定义","cwd":"/home/mj/项目 A "}
        ]}
        """#.utf8)
        XCTAssertEqual(try assembler.append(switched)?.activeDirectory, "/home/mj/项目 A ")
        let legacy = Data(#"{"epoch":"2","revision":"1","part":0,"parts":1,"session":"other","barRow":null,"activeTabId":"1","tabs":[{"id":"1","title":"Tab #1"}]}"#.utf8)
        let other = try XCTUnwrap(assembler.append(legacy))
        XCTAssertNil(other.activeDirectory)
    }

    func testTerminalProcessIconsMatchAliasesAndVersionedExecutables() {
        let groups: [(TerminalProcessIcon, [String])] = [
            (.symbol("arrow.up.right.circle"), ["agy", "Antigravity"]),
            (.glyph("\u{f0320}"), ["python", "Python3.12", "pythonw3", "pypy3", "ipython"]),
            (.glyph("\u{f219}"), ["ruby", "ruby3.3", "jruby", "irb", "bundle"]),
            (.glyph("\u{e7a8}"), ["rustc", "cargo"]),
            (.glyph("\u{e83a}"), ["nvim", "neovim"]),
            (.symbol("terminal"), ["zsh", "python3-config", "ruby3.3.", "unknown"])
        ]
        for (icon, names) in groups {
            for name in names {
                XCTAssertEqual(TerminalProcessIcon(processName: name), icon, name)
            }
        }
        XCTAssertEqual(TerminalProcessIcon(processName: nil), .symbol("terminal"))
    }

    #if os(macOS)
    @MainActor
    func testSPCRecognizesControlDWithoutStealingOtherShortcuts() throws {
        func key(_ modifiers: NSEvent.ModifierFlags, _ characters: String, _ plain: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                          timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                                          charactersIgnoringModifiers: plain, isARepeat: false, keyCode: 2))
        }
        XCTAssertTrue(MetalTerminalView.isSPCShortcut(try key(.control, "\u{04}", "d")))
        XCTAssertTrue(MetalTerminalView.isSPCShortcut(try key(.control, "d", "d")))
        XCTAssertFalse(MetalTerminalView.isSPCShortcut(try key(.command, "d", "d")))
        XCTAssertFalse(MetalTerminalView.isSPCShortcut(try key([.shift, .control], "\u{04}", "D")))
        XCTAssertFalse(MetalTerminalView.isSPCShortcut(try key(.control, "\t", "\t")))
    }

    func testTabShortcutsUseDisplayOrderAndWrapRelativeToTheActiveTab() throws {
        let payload = Data(#"{"epoch":"1","revision":"1","part":0,"parts":1,"session":"main","barRow":null,"activeTabId":"8","tabs":[{"id":"8","title":"First"},{"id":"3","title":"Second"},{"id":"20","title":"Last"}]}"#.utf8)
        var assembler = NativeStatusSnapshot.Assembler()
        let snapshot = try XCTUnwrap(assembler.append(payload))

        XCTAssertEqual(TerminalTabShortcut.number(1).tabID(in: snapshot), 8)
        XCTAssertEqual(TerminalTabShortcut.number(2).tabID(in: snapshot), 3)
        XCTAssertNil(TerminalTabShortcut.number(4).tabID(in: snapshot))
        XCTAssertEqual(TerminalTabShortcut.next.tabID(in: snapshot), 3)
        XCTAssertEqual(TerminalTabShortcut.previous.tabID(in: snapshot), 20)
    }
    #endif
}
