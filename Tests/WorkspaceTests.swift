import XCTest
@testable import ErhuX

@MainActor
final class WorkspaceTests: XCTestCase {
    private func workspace(_ root: String = "/project", key: String = UUID().uuidString) -> WorkspaceProject {
        let remote = ReviewRemote(profile: ServerProfile(), token: Data("test-only".utf8), root: root)
        let info = ReviewStore.Project(root: root, branch: "main", git: true, canDelete: true)
        return WorkspaceProject(key: key, remote: remote, info: info)
    }

    private func open(_ name: String, in project: WorkspaceProject) async -> ReviewStore {
        project.active.cache.setObject(Data(name.utf8) as NSData, forKey: ("read:" + name) as NSString)
        let group = project.openFile(name, diff: false)
        await group.pending?.value
        return group
    }

    func testSwitchPreservesInactiveDraftAndStopsOnSaveFailure() async throws {
        let desk = WorkspaceDesk()
        let project = workspace()
        desk.projects = [project, workspace("/other")]
        let group = await open("one", in: project)
        group.editing = true
        group.draft = "pending-1"
        _ = await open("two", in: project)
        group.editing = true
        group.draft = "pending-2"
        desk.current = desk.projects.last
        XCTAssertEqual(desk.switchState, .drafts)
        let failed = await desk.saveBeforeSwitch { _ in }
        XCTAssertFalse(failed)
        XCTAssertTrue(group.isDirty(ReviewTab("one")))
        XCTAssertTrue(group.isDirty(ReviewTab("two")))
        var saved: [String] = []
        let success = await desk.saveBeforeSwitch { item in
            saved.append(item.draft)
            item.editing = false
        }
        XCTAssertTrue(success)
        XCTAssertEqual(saved, ["pending-1", "pending-2"])
        XCTAssertEqual(desk.switchState, .ready)
        group.saving = true
        XCTAssertEqual(desk.switchState, .saving)
        group.saving = false
        project.detached.append(project.newGroup())
        XCTAssertEqual(desk.switchState, .detached)
    }

    func testWorkspaceFollowsFocusedTerminal() async throws {
        let desk = WorkspaceDesk()
        let first = TerminalSession(name: "test")
        let second = TerminalSession(name: "test")
        first.state = .attached
        second.state = .attached
        desk.primary = first
        desk.splitTerminal.second = second
        XCTAssertTrue(desk.session === first)
        desk.splitTerminal.focus(true, primary: first)
        XCTAssertTrue(desk.session === second)
        let recipient = try XCTUnwrap(second.voiceTarget)
        desk.splitTerminal.focus(false, primary: first)
        XCTAssertTrue(desk.terminal(for: recipient) === second)
        desk.splitTerminal.second = nil
        XCTAssertNil(desk.terminal(for: recipient))
        XCTAssertTrue(desk.session === first)
    }

    func testDropAtEitherEdgeUsesStableIDs() {
        var ids = [1, 2, 3, 4]
        ids.moveTab(3, relativeTo: 1, after: false)
        XCTAssertEqual(ids, [3, 1, 2, 4])
        ids.moveTab(1, relativeTo: 4, after: true)
        XCTAssertEqual(ids, [3, 2, 4, 1])
        ids.moveTab(4, relativeTo: 2, after: false)
        ids.moveTab(4, relativeTo: 4, after: true)
        ids.moveTab(2, relativeTo: 5, after: true)
        ids.moveTab(10, relativeTo: 3, after: false)
        XCTAssertEqual(ids, [3, 4, 2, 1])
    }

    func testReorderingDoesNotChangeEditorOrItsSelection() async {
        let project = workspace()
        let a = ReviewTab("a.swift"), b = ReviewTab("b.swift"), c = ReviewTab("c.swift")
        for name in [a, b, c] { _ = await open(name.path, in: project) }
        let group = project.active
        group.select(b)
        await group.pending?.value
        group.editing = true
        group.draft = "pending"
        let revision = group.revision
        group.move(c, relativeTo: a, after: false)
        XCTAssertEqual(group.tabs, [c, a, b])
        XCTAssertEqual(group.currentTab, b)
        XCTAssertEqual(group.draft, "pending")
        XCTAssertEqual(group.revision, revision)
        let keys = ReviewTabContext(tabs: group.tabs, current: b, select: group.select)
        XCTAssertEqual(keys.tab(for: .number(1)), c)
        XCTAssertEqual(keys.tab(for: .next), c)
        XCTAssertEqual(keys.tab(for: .previous), a)
    }

    func testMoveDraftAcrossGroupsKeepsIdentityAndConflictAfterRename() async throws {
        let project = workspace()
        let desk = WorkspaceDesk()
        project.desk = desk
        _ = await open("README.swift", in: project)
        let one = await open("src/Main.swift", in: project)
        let tab = try XCTUnwrap(one.currentTab)
        let id = one.documentID(tab)
        one.editing = true
        one.draft = "local changes"
        one.conflicts.insert(tab)
        one.capturePosition = { .init(y: 61, highlight: 3, selection: NSRange(location: 1, length: 4)) }
        XCTAssertFalse(project.move(tab, from: one, to: one, edge: .bottom))
        project.canStack = true
        XCTAssertTrue(project.move(tab, from: one, to: one, edge: .bottom))
        let two = project.active
        XCTAssertEqual(project.groups.count, 2)
        XCTAssertFalse(two === one)
        XCTAssertTrue(two.editing)
        XCTAssertEqual(two.positions[tab.path]?[.source]?.selection, NSRange(location: 1, length: 4))
        XCTAssertEqual(one.currentTab, ReviewTab("README.swift"))
        XCTAssertNotNil(one.deletionError(for: .init(id: "src", dir: true)))
        XCTAssertFalse(project.move(tab, from: two, to: one, edge: .bottom))
        for group in project.all { group.didMove(.init(id: "src", dir: true), to: "new") }
        let renamed = ReviewTab("new/Main.swift")
        XCTAssertTrue(two.conflicts.contains(renamed))
        XCTAssertEqual(two.documentID(renamed), id)
        XCTAssertEqual(two.draft, "local changes")
        XCTAssertTrue(project.move(renamed, from: two, to: one))
        XCTAssertEqual(project.groups.count, 1)
        XCTAssertEqual(one.documentID(renamed), id)
        XCTAssertEqual(one.draft, "local changes")
        one.close([renamed])
        XCTAssertTrue(one.tabs.contains(renamed))
    }

    func testDetachedTabIsReturnedOnlyOnce() async throws {
        let desk = WorkspaceDesk()
        let project = workspace()
        project.desk = desk
        defer { UserDefaults.standard.removeObject(forKey: project.key) }
        let source = await open("main.swift", in: project)
        let tab = try XCTUnwrap(source.currentTab)
        source.editing = true
        source.draft = "not on disk"
        let window = try XCTUnwrap(WorkspaceWindow(source: source, tab: tab))
        XCTAssertTrue(window.attach())
        XCTAssertFalse(window.attach())
        XCTAssertEqual(window.group.draft, "not on disk")
        XCTAssertTrue(source.tabs.isEmpty)
        let returned = project.openFile(tab.path, diff: false)
        XCTAssertTrue(returned === source)
        window.returnTabs()
        window.returnTabs()
        XCTAssertTrue(project.detached.isEmpty)
        XCTAssertEqual(source.tabs, [tab])
        XCTAssertEqual(source.draft, "not on disk")
    }

    func testProjectIsolationAndLayoutPrivacy() async throws {
        let server = UUID()
        let key = WorkspaceProject.key(server, "main", "/one")
        XCTAssertNotEqual(key, WorkspaceProject.key(server, "main", "/two"))
        XCTAssertNotEqual(key, WorkspaceProject.key(server, "other", "/one"))
        XCTAssertNotEqual(key, WorkspaceProject.key(UUID(), "main", "/one"))
        let desk = WorkspaceDesk()
        let first = workspace("/one", key: key)
        first.desk = desk
        let other = workspace("/two")
        other.desk = desk
        defer {
            for project in [first, other] { UserDefaults.standard.removeObject(forKey: project.key) }
        }
        let source = await open("file.swift", in: first)
        source.editing = true
        source.draft = "my-private-draft"
        first.openPort(5173, route: "/?private-query#token")
        first.canTile = true
        let tab = ReviewTab(port: 5173)
        XCTAssertTrue(first.move(tab, from: source, to: source, edge: .right))
        first.split = 0.46
        desk.ratio = 0.52
        desk.sidebarWidth = 260
        let second = await open("file.swift", in: other)
        XCTAssertFalse(second.editing)
        XCTAssertFalse(other.move(tab, from: first.active, to: second))
        let bytes = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        for secret in ["my-private-draft", "private-query", "test-only"] {
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secret))
        }
        let copy = workspace("/one", key: key)
        copy.desk = desk
        desk.select(copy)
        copy.active.cache.setObject(Data() as NSData, forKey: "read:file.swift")
        copy.restore()
        XCTAssertEqual(copy.layout, first.layout)
        XCTAssertEqual(copy.active.currentTab, tab)
        XCTAssertEqual(copy.groups.count, 2)
        XCTAssertFalse(copy.stacked)
        XCTAssertEqual(copy.split, 0.46)
        XCTAssertEqual(desk.sidebarWidth, 260)
        XCTAssertEqual(desk.ratio, 0.52)
    }

    func testMiniRotationReservesTerminalAndAdaptsSidebar() {
        func geometry(_ width: CGFloat, _ sidebar: Bool, _ maximize: Bool = false) -> WorkspaceGeometry {
            WorkspaceGeometry(width: width, cell: 11, showSidebar: sidebar, showInspector: true,
                              sidebarWidth: 224, ratio: 0.43, maximized: maximize)
        }
        let portrait = geometry(756, true)
        XCTAssertTrue(portrait.coversTerminal)
        XCTAssertTrue(portrait.drawer)
        XCTAssertEqual(portrait.terminal, 756)
        let landscape = geometry(1158, true)
        XCTAssertTrue(landscape.drawer)
        XCTAssertFalse(landscape.coversTerminal)
        XCTAssertEqual(landscape.terminal, geometry(1158, false).terminal)
        XCTAssertGreaterThanOrEqual(landscape.terminal, 676)
        XCTAssertGreaterThanOrEqual(landscape.inspector, 340)
        XCTAssertEqual(landscape.terminal + landscape.inspector, 1158, accuracy: 0.5)
        XCTAssertEqual(geometry(1158, true, true).inspector, 1158)
        let desktop = geometry(1540, true)
        XCTAssertFalse(desktop.drawer)
        XCTAssertEqual(desktop.sidebar, 224)
        XCTAssertEqual(desktop.sidebar + desktop.terminal + desktop.inspector, 1540, accuracy: 0.5)
        XCTAssertTrue(geometry(390, false).coversTerminal)
    }

    func testOpeningFirstFileDismissesOnlyAnOverlappingSidebar() {
        for width: CGFloat in [756, 1158, 1540] {
            let desk = WorkspaceDesk()
            let project = workspace()
            project.desk = desk
            desk.select(project)
            desk.sidebar = true
            let geometry = WorkspaceGeometry(width: width, cell: 11, showSidebar: true, showInspector: false,
                                             sidebarWidth: 224, ratio: 0.43, maximized: false)
            desk.drawer = geometry.drawer
            desk.drawerWithInspector = geometry.drawerWithInspector
            desk.focus(project.active)
            XCTAssertTrue(desk.inspector)
            XCTAssertFalse(desk.terminalFocus)
            XCTAssertEqual(desk.sidebar, width == 1540)
        }
    }

    func testSplitOperationQueuesKeepTheirSourceAndDrainOnce() throws {
        let desk = WorkspaceDesk()
        let main = TerminalSession(name: "main")
        let other = TerminalSession(name: "main")
        desk.primary = main
        desk.splitTerminal.second = other
        main.state = .attached
        other.state = .attached
        let upload = RemoteOperation(offer: .init(action: .put, name: Data("file".utf8)))
        let page = RemoteOperation(offer: .init(action: .web, name: Data("open".utf8)))
        let download = RemoteOperation(offer: .init(action: .get, name: Data("out".utf8)))
        main.enqueueOperation(upload)
        main.enqueueOperation(download)
        other.enqueueOperation(page)
        let first = try XCTUnwrap(desk.nextOperation())
        XCTAssertTrue(first.0 === main && first.1 === upload)
        let second = try XCTUnwrap(desk.nextOperation())
        XCTAssertTrue(second.0 === other && second.1 === page)
        let last = try XCTUnwrap(desk.nextOperation())
        XCTAssertTrue(last.0 === main && last.1 === download)
        XCTAssertNil(desk.nextOperation())
        other.enqueueOperation(page)
        XCTAssertTrue(desk.nextOperation()?.0 === other)
        XCTAssertNil(desk.nextOperation())
    }

    func testConsoleSummaryDropsSensitiveValues() {
        let summary = WorkspaceBrowser.sanitized("GET /demo?a=123#private\ncookie: session=abc\nBearer example")
        XCTAssertTrue(summary.contains("GET /demo"))
        for secret in ["123", "private", "session=abc", "example"] {
            XCTAssertFalse(summary.contains(secret))
        }
    }

    func testWatchCoalescesByFolderAndRescansOnlyWhenNecessary() {
        let files = WorkspaceWatchEvent(files: true, git: false, overflow: false, paths: ["src/foo", "test/b"])
        let git = WorkspaceWatchEvent(files: false, git: true, overflow: false, paths: ["src/foo"])
        let event = files.merging(git)
        XCTAssertEqual(Set(event.paths), ["src/foo", "test/b"])
        XCTAssertTrue(event.git && event.files)
        XCTAssertTrue(event.affects("src/foo/a.swift"))
        XCTAssertFalse(event.affects("src/food"))
        XCTAssertEqual(event.folders(["src", "docs"]), ["src"])
        XCTAssertEqual(event.merging(.rescan), .rescan)
        XCTAssertEqual(WorkspaceWatchEvent.rescan.folders(["src"]), ["", "src"])
        let ignore = WorkspaceWatchEvent(files: true, git: true, overflow: false, paths: [".gitignore"])
        XCTAssertEqual(ignore.folders(["src", "test"]), ["", "src", "test"])
        let burst = WorkspaceWatchEvent(files: true, git: false, overflow: false, paths: (1...513).map(String.init))
        XCTAssertEqual(event.merging(burst), .rescan)
    }

    func testSourceAndDiffFeedbackUseLogicalLineNumbers() throws {
        let text = "第一行\r\n👋🏽\r\n第三行\n四"
        let range = try XCTUnwrap(ReviewStore.lineRange(in: text, start: 2, end: 3))
        XCTAssertEqual(WorkspaceFeedback.snippet(text, selection: range, path: "a.swift", diff: nil),
                       "a.swift L2–L3\n👋🏽\r\n第三行")
        XCTAssertNil(ReviewStore.lineRange(in: text, start: 99, end: 99))
        let patch = ReviewDiff("@@ -99,2 +85,2 @@\n unchanged\n-before\n+after\n")
        let old = (patch.display as NSString).range(of: "before")
        let new = (patch.display as NSString).range(of: "after")
        let deleted = WorkspaceFeedback.snippet(patch.display, selection: old, path: "a", diff: patch)
        let inserted = WorkspaceFeedback.snippet(patch.display, selection: new, path: "a", diff: patch)
        XCTAssertTrue(deleted?.hasPrefix("a original L100\n") == true)
        XCTAssertTrue(inserted?.hasPrefix("a L86\n") == true)
        XCTAssertNil(WorkspaceFeedback.snippet(text, selection: NSRange(location: NSNotFound, length: 0), path: "a", diff: nil))
    }

    func testFeedbackRequiresSameTerminalAndExplicitDetails() {
        let id = UUID()
        let first = VoiceTarget(connection: id, session: "main", epoch: 7, tab: 8)
        let other = VoiceTarget(connection: id, session: "main", epoch: 7, tab: 9)
        let board = WorkspaceFeedback()
        board.add("element", details: "computed styles", image: Data([1]), to: first)
        board.add("code", to: other)
        XCTAssertNotNil(board.error)
        XCTAssertFalse(board.items[0].attach)
        XCTAssertEqual(board.target, first)
        XCTAssertEqual(board.prompt, "[1] element")
        board.items[0].includeDetails = true
        board.add("code", to: first)
        XCTAssertEqual(board.prompt, "[1] computed styles\n\n[2] code")
    }

    func testPreviewRequestsOnlyOpenWorkspaceHTMLOrHTTPDevelopmentServers() {
        func link(_ path: String) -> TerminalLinkTarget? {
            WebAgentQuery(session: "main", pane: 1, cmd: "open", selector: nil, script: nil, target: path).link
        }
        guard case .localPort(let number, let route, _) = link("http://localhost:5173/hello?a=1#b") else {
            return XCTFail("Expected an HTTP development server")
        }
        XCTAssertEqual(number, 5173)
        XCTAssertEqual(route, "/hello?a=1#b")
        XCTAssertNotNil(link("8080"))
        XCTAssertNotNil(link("./docs/index.html"))
        XCTAssertNil(link("https://example.com"))
        XCTAssertNil(link("javascript:alert(1)"))
        XCTAssertNil(link("./private.txt"))
    }
}
