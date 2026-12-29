import XCTest

@testable import ErhuX

@MainActor
final class WorkbenchTests: XCTestCase {
    func testQuickOpenAndLine() async {
        XCTAssertTrue(FileSearch.matches("r p t", "src/Report.tsx"))
        XCTAssertTrue(FileSearch.matches("月收", "数据/月度收益.csv"))
        XCTAssertFalse(FileSearch.matches("strx", "Report.tsx"))
        XCTAssertEqual(FileSearch.location("a:b.swift:123").0, "a:b.swift")
        XCTAssertEqual(FileSearch.location("a:b.swift:123").1, 123)
        XCTAssertNil(FileSearch.location("a:0").1)
        XCTAssertNil(FileSearch.location("a:-8").1)
    }

    func testPinKeepsRelativeOrderAndIdentity() async throws {
        let tabs = try JSONDecoder().decode(
            [NativeStatusSnapshot.Tab].self,
            from: Data(#"[{"id":"8","title":"one"},{"id":"5","title":"two"},{"id":"77","title":"three"}]"#.utf8))
        let snapshot = NativeStatusSnapshot(
            version: .init(epoch: 7, revision: 2), session: "main", activeTabID: 8, metrics: nil, tabs: tabs)
        let styles = TerminalTabStyles()
        styles.edit(snapshot, 77) {
            $0.pinned = true
            $0.symbol = .bot
        }
        styles.edit(snapshot, 5) { $0.pinned = true }
        let ordered = styles.ordered(snapshot)
        XCTAssertEqual(ordered.tabs.map(\.id), [5, 77, 8])
        XCTAssertEqual(ordered.activeTabID, 8)
        XCTAssertEqual(styles.style(snapshot, 77).icon, "sparkles")
        let other = NativeStatusSnapshot(
            version: .init(epoch: 8, revision: 1), session: "main", activeTabID: 8, metrics: nil, tabs: tabs)
        XCTAssertEqual(styles.ordered(other).tabs.map(\.id), [8, 5, 77])
    }

    func testCSVQuotesBOMAndLimits() async throws {
        let table = try DataTable("\u{FEFF}date,,name\r\nMon,\"1,250.25\",\"A \"\"B\"\"\r\nC\"\r\nTue,4,")
        XCTAssertEqual(table.columns, ["date", "#2", "name"])
        XCTAssertEqual(table.rows.count, 2)
        XCTAssertEqual(table.value(0, 2), "A \"B\"\r\nC")
        XCTAssertEqual(DataTable.number(table.value(0, 1)), 1250.25)
        XCTAssertEqual(table.value(1, 2), "")
        XCTAssertEqual(try DataTable("a\tb\n\"q\tr\"\tb", tsv: true).value(0, 0), "q\tr")
        XCTAssertThrowsError(try DataTable("a,b\nx,\"abc"))
        XCTAssertThrowsError(try DataTable("a,b\nx,\"abc\"x"))
        XCTAssertThrowsError(try DataTable(String(repeating: "c,", count: 512) + "last"))
        XCTAssertNil(DataTable.number("NaN"))
    }

    func testTableSortCompareFilterAndPlot() async throws {
        let first = try DataTable("id,time,rate\nQ1,12,8%\nQ2,3,2%\nX,6,1%")
        let second = try DataTable("id,rate,time\nQ2,2%,3\nQ1,7%,12")
        let view = try first.view(.init(filter: "q", sort: 1, selected: [1, 2]), comparing: second)
        XCTAssertEqual(view.order, [1, 0])
        XCTAssertEqual(view.series.map(\.average), [7.5, 5])
        XCTAssertEqual(view.series[0].points.map(\.number), [3, 12])
        XCTAssertEqual(view.differences, [0: [2]])
        let desc = try first.view(.init(sort: 1, descending: true), comparing: second)
        XCTAssertEqual(desc.order, [0, 2, 1])
        XCTAssertEqual(desc.differences[2], [0])
    }

    func testPartialStageTargetsIndexAndBindsCommitToRef() async throws {
        for code in ["MM", "AM"] {
            let info = RepositorySummary(branch: "feature/a", head: "base", index: "index", upstream: nil,
                branches: [], changes: [.init(path: "one", status: code)], commits: [], marks: [])
            XCTAssertTrue(info.changes[0].staged && info.changes[0].unstaged)
            XCTAssertEqual(info.comparison(staged: true), ["from": "base", "to": "index"])
            XCTAssertEqual(info.comparison(staged: false), ["from": "index"])
            XCTAssertEqual(info.commitRequest("test")?["expectedRef"], "refs/heads/feature/a")
            XCTAssertEqual(info.commitRequest("test")?["index"], info.comparison(staged: true)?["to"])
            XCTAssertNil(info.commitRequest("  "))
        }
    }

    func testDraftKeptUntilTransportAcceptsAndNeverSilentlyRetried() async throws {
        let queue = FollowUpQueue()
        queue.append("pending", to: VoiceTarget(connection: UUID(), session: "main", epoch: 1, tab: 2))
        let item = try XCTUnwrap(queue.items.first)
        var complete: ErhuConnection.Delivery?
        queue.submit(item) { complete = $0 }
        XCTAssertEqual(queue.items, [item])
        queue.submit(item) { _ in XCTFail("duplicate send") }
        complete?(false)
        XCTAssertNil(queue.sending)
        XCTAssertEqual(queue.items, [item])
        XCTAssertNotNil(queue.note)
        queue.submit(item) { $0(true) }
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testDraftQueueKeepsTargets() async throws {
        let queue = FollowUpQueue()
        let a = VoiceTarget(connection: UUID(), session: "main", epoch: 8, tab: 1)
        let b = VoiceTarget(connection: a.connection, session: "main", epoch: 8, tab: 2)
        queue.append("one", to: a)
        queue.append(" ", to: a)
        queue.append("two", to: b)
        queue.move(1, by: -1)
        queue.merge(0)
        XCTAssertEqual(queue.items.map(\.text), ["two", "one"])
        let first = try XCTUnwrap(queue.items.first)
        queue.retarget(first.id, to: a)
        queue.edit(first.id, text: "new")
        queue.merge(0)
        XCTAssertEqual(queue.items.map(\.text), ["new\none"])
        XCTAssertEqual(queue.items.first?.target, a)
        queue.remove(first.id)
        XCTAssertTrue(queue.items.isEmpty)
    }

    private func task(_ state: String?, _ changes: [String: Any] = [:]) throws -> TerminalTask {
        var data: [String: Any] = [
            "session": "main", "instance": "p1", "title": "chart", "tab": 3, "pane": 8, "process": "codex",
            "cwd": "/repo", "updated": state == "working" ? 15 : 22, "single": true, "program": "code", "generation": 1, "started": 10, "transition": 12,
        ]
        if let state { data["activity"] = ["state": state, "app": "Codex"] }
        for (key, value) in changes { data[key] = value }
        return try JSONDecoder().decode(TerminalTask.self, from: JSONSerialization.data(withJSONObject: data))
    }

    func testAutoSendRequiresVerifiedTransition() async throws {
        let working = try task("working")
        let done = try task("done")
        XCTAssertTrue(FollowUpQueue.completed(working, done))
        XCTAssertNil(working.event)
        XCTAssertNotNil(done.event)
        XCTAssertFalse(FollowUpQueue.completed(done, done))
        for state in ["working", "blocked", "error"] {
            XCTAssertFalse(try FollowUpQueue.completed(working, task(state)))
        }
        let changes: [String: Any] = [
            "single": false, "session": "alt", "tab": 5, "pane": 9, "instance": "p2", "cwd": "/other", "process": "sh",
            "program": "next", "updated": 15, "activity": ["app": "Claude", "state": "done"],
        ]
        for (key, value) in changes {
            XCTAssertFalse(try FollowUpQueue.completed(working, task("done", [key: value])), key)
        }
    }

    func testTaskGenerationAndNotificationIdentity() async throws {
        for program in [NSNull(), "code"] as [Any] {
            let source = try task("working", ["program": program])
            XCTAssertFalse(try FollowUpQueue.completed(source, task("done", ["program": program, "started": 20, "generation": 2])))
            XCTAssertFalse(try FollowUpQueue.completed(source, task("done", ["program": program, "generation": NSNull()])))
        }
        let blocked = try task("blocked")
        let done = try task("done")
        let input = try XCTUnwrap(TaskInput(done, text: "hello", bracketed: true))
        let packet = try XCTUnwrap(input.frame(requestID: 32, epoch: 123, tab: 3))
        XCTAssertEqual(packet.kind, .taskInput)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: packet.payload.dropFirst(20)) as? [String: Any])
        XCTAssertEqual(payload["generation"] as? Int, 1)
        XCTAssertEqual(payload["pane"] as? Int, 8)
        XCTAssertNil(TaskInput(blocked, text: "hello", bracketed: false))
        XCTAssertEqual(blocked.event, try task("blocked", ["updated": 91]).event)
        XCTAssertNotEqual(blocked.event, try task("blocked", ["transition": 13]).event)
    }

    func testNotificationsStayReadUntilAnotherTransition() async throws {
        let working = try task("working")
        let wait = try task("blocked")
        let heartbeat = try task("blocked", ["updated": 892])
        var settings = TaskInbox.Settings()
        XCTAssertTrue(WorkspaceAlerts.shouldNotify(wait, since: working, settings: settings))
        XCTAssertFalse(WorkspaceAlerts.shouldNotify(heartbeat, since: wait, settings: settings))
        settings.seen = wait.event
        XCTAssertFalse(WorkspaceAlerts.shouldNotify(heartbeat, since: nil, settings: settings))
        let next = try task("blocked", ["transition": 17, "updated": 911])
        XCTAssertTrue(WorkspaceAlerts.shouldNotify(next, since: working, settings: settings))
        XCTAssertFalse(WorkspaceAlerts.shouldNotify(working, since: wait, settings: settings))
        settings.muted = true
        XCTAssertFalse(WorkspaceAlerts.shouldNotify(next, since: working, settings: settings))
    }

    func testRerunChecksOriginalCommandDirectoryEvenBeforeHistoryOpened() async throws {
        let here = try task(nil, ["process": "zsh"])
        let elsewhere = try task(nil, ["process": "zsh", "cwd": "/other"])
        let block = try JSONDecoder().decode(ShellBlock.self,
            from: Data(#"{"command":"cat one","output":"ok","cwd":"/repo","ended":90}"#.utf8))
        XCTAssertTrue(block.canRepeat(in: here))
        XCTAssertFalse(block.canRepeat(in: elsewhere))
        let unknown = try JSONDecoder().decode(ShellBlock.self, from: Data(#"{"command":"cat one","output":""}"#.utf8))
        XCTAssertFalse(unknown.canRepeat(in: here))
    }

    func testCommandRerunOnlyInShell() async throws {
        XCTAssertTrue(try ShellBlock.canRun(in: task(nil, ["process": "zsh"])))
        XCTAssertFalse(try ShellBlock.canRun(in: task("working", ["process": "zsh"])))
        XCTAssertFalse(try ShellBlock.canRun(in: task(nil, ["process": "vim"])))
        XCTAssertFalse(try ShellBlock.canRun(in: task(nil, ["process": "sh", "single": false])))
    }

    func testDiffHunkBytesAndReviewIdentity() async {
        let first = "@@ -1 +1 @@\n-旧\r\n+新\r\n"
        let second = "@@ -8 +8 @@\n-line\n+more\n\\ No newline at end of file\n"
        func file(_ new: String, _ mode: String) -> CombinedReview.File {
            .init(
                path: "one.md", old: "a", new: new, status: "M",
                patch: "diff --git a/one.md b/one.md\n" + first + second, regular: true, modes: mode, sources: nil)
        }
        let f = file("b", "644")
        XCTAssertEqual(f.hunks, [first, second])
        XCTAssertNotEqual(f.fingerprint, file("c", "644").fingerprint)
        XCTAssertNotEqual(f.fingerprint, file("b", "755").fingerprint)
    }

    func testHandoffNeverKeepsWebSecrets() async {
        XCTAssertEqual(WorkspaceHandoff.pathOnly("/app/index?key=value#fragment"), "/app/index")
        XCTAssertEqual(WorkspaceHandoff.pathOnly("/app#fragment"), "/app")
        for url in ["https://host/a", "//host", "/\\host", "relative"] {
            XCTAssertEqual(WorkspaceHandoff.pathOnly(url), "/")
        }
    }
}
