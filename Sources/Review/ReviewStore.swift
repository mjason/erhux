import Foundation
import Network
import Observation

struct ReviewRemote: Sendable {
    let profile: ServerProfile
    let token: Data
    var root: String
    var client: String? = nil

    struct Request: Encodable {
        let client: String?
        let op, cwd, path, base, previous: String
        let original: Int
        let port: UInt16
        let dir: Bool?
        let destination: String?
        let overwrite: Bool?
    }

    struct DetectedPort: Decodable, Equatable, Identifiable, Sendable {
        let port: UInt16
        let pid: UInt32?
        let process: String?
        let cwd: String?
        let inWorkspace: Bool
        let allowed: Bool

        var id: UInt16 { port }
    }

    struct ResolvedPath: Decodable, Equatable, Sendable {
        let root: String
        let path: String
        let dir: Bool
        let git: Bool
        let branch: String
        let line: Int?
        let endLine: Int?
        let inActiveWorkspace: Bool
    }

    func fetchPorts() async throws -> [DetectedPort] {
        let data = try await fetch("ports")
        return try JSONDecoder().decode([DetectedPort].self, from: data)
    }

    func resolvePath(_ rawPath: String) async throws -> ResolvedPath {
        let data = try await fetch("resolvePath", rawPath)
        return try JSONDecoder().decode(ResolvedPath.self, from: data)
    }

    func fetch(
        _ op: String, _ path: String = "", base: String = "HEAD",
        port: UInt16 = 0, previous: String = "", original: Data = Data(), replacement: Data = Data(),
        dir: Bool? = nil, destination: String? = nil, overwrite: Bool? = nil
    ) async throws -> Data {
        guard #available(macOS 26, iOS 26, *) else { throw ErhuError.server(String(localized: "Code review requires macOS 26 or iOS 26 or later.")) }
        let request = Request(
            client: client, op: op, cwd: root, path: path, base: base, previous: previous, original: original.count,
            port: port, dir: dir, destination: destination, overwrite: overwrite)
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try Task.checkCancellation()
                let tunnel = profile.makeTunnel()
                defer { withExtendedLifetime(tunnel) {} }
                let stream = try await ErhuOperationStream(tunnel.openStream())
                let header = try JSONEncoder().encode(request)
                let hasBody = op == "save" || op == "tools"
                try await stream.send(.workspace, token + header, finish: !hasBody)
                if hasBody {
                    for bytes in [original, replacement] {
                        for i in stride(from: 0, to: bytes.count, by: ErhuFrame.maxPayload) {
                            try Task.checkCancellation()
                            try await stream.send(
                                .data, bytes.subdata(in: i..<min(i + ErhuFrame.maxPayload, bytes.count)))
                        }
                    }
                    try await stream.send(.done, finish: true)
                }
                var data = Data()
                while true {
                    try Task.checkCancellation()
                    let frame = try await stream.next()
                    switch frame.kind {
                    case .done: return data
                    case .data where data.count + frame.payload.count <= 16 << 20: data.append(frame.payload)
                    case .error: throw ErhuError.server(String(decoding: frame.payload, as: UTF8.self))
                    default: throw ErhuError.invalidFrame
                    }
                }
            }
            group.addTask {
                // Recursive remote operations may run well beyond a single document read.
                let recursive = (op == "tools" && ["push", "launch", "merge", "createWorktrees", "checks"].contains(path)) || (dir == true && (op == "move" || op == "delete"))
                try await Task.sleep(for: .seconds(recursive || op == "copy" ? 300 : 45))
                throw ErhuError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw ErhuError.disconnected }
            return result
        }
    }
}

struct ReviewNode: Identifiable {
    struct Entry: Decodable {
        let name: String
        let dir: Bool
        let ignored: Bool?
    }
    let id: String
    let dir: Bool
    var ignored = false
    var name: String { (id as NSString).lastPathComponent }
    var depth: Int { id.filter { $0 == "/" }.count }

    func contains(_ path: String) -> Bool {
        path == id || (dir && path.hasPrefix(id + "/"))
    }

    static func sorted(_ rows: [Self]) -> [Self] {
        rows.sorted {
            $0.dir == $1.dir ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.dir
        }
    }
}

enum ReviewMode: String, CaseIterable, Hashable, Codable {
    case source, preview, diff

    var title: String {
        switch self {
        case .source: String(localized: "Source")
        case .preview: String(localized: "Preview")
        case .diff: String(localized: "Diff")
        }
    }
}

struct ReviewTab: Hashable, Codable {
    let path: String
    let port: UInt16

    init(_ path: String) {
        self.path = path
        port = 0
    }

    init(port: UInt16) {
        path = "localhost:\(port)"
        self.port = port
    }

    var name: String { (path as NSString).lastPathComponent }

    // Only show as much of the parent path as is needed to distinguish duplicates.
    func qualifier(among tabs: [Self]) -> String? {
        let others = tabs.filter { $0 != self && $0.name == name }
        guard !others.isEmpty else { return nil }
        if port != 0 { return String(localized: "Preview") }
        let parents = path.split(separator: "/").dropLast()
        for depth in 1...max(1, parents.count) {
            let suffix = parents.suffix(depth)
            if !others.contains(where: { $0.path.split(separator: "/").dropLast().suffix(depth).elementsEqual(suffix) }) {
                return suffix.isEmpty ? "./" : suffix.joined(separator: "/")
            }
        }
        return "./" + parents.joined(separator: "/")
    }
}

@MainActor @Observable
final class ReviewStore {
    struct Project: Decodable {
        let root, branch: String
        let git: Bool
        var canDelete: Bool?
        var canManageFiles: Bool?
        var canTransfer: Bool?
        var canPreview: Bool?
        var canPorts: Bool?
        var canTunnel: Bool?
        var canWatch: Bool?
        var canResolvePath: Bool?
        var canWorkbench: Bool?

        func absolutePath(for relativePath: String) -> String {
            root + (root.hasSuffix("/") ? "" : "/") + relativePath
        }
    }
    var remote: ReviewRemote
    var project: Project?
    weak var workspace: WorkspaceProject?
    private var standaloneClipboard: ReviewClipboard?
    var clipboard: ReviewClipboard? {
        get { workspace?.clipboard ?? standaloneClipboard }
        set {
            if let workspace { workspace.clipboard = newValue } else { standaloneClipboard = newValue }
        }
    }
    var routes: [UInt16: String] = [:]
    private(set) var browsers = [ReviewTab: WorkspaceBrowser]()
    var browser: WorkspaceBrowser? {
        guard mode == .preview, let currentTab else { return nil }
        return browsers[currentTab]
    }
    func openBrowser() -> WorkspaceBrowser? {
        guard let tab = currentTab, mode == .preview, port > 0 || isHTML else { return nil }
        let route = routes[port] ?? "/"
        if let live = browsers[tab], live.scripts == scriptsEnabled, live.client == remote.client {
            live.resume(remote: remote, path: route)
            return live
        }
        browsers[tab]?.stop()
        let page = WorkspaceBrowser(tab: tab, scripts: scriptsEnabled, remote: remote, route: route,
                                    session: workspace?.desk?.owner(of: remote.client))
        browsers[tab] = page
        return page
    }
    var linkedRange: NSRange?
    var jumpSerial = 0
    @ObservationIgnored var capturePosition: (() -> Position?)?
    var conflicts = Set<ReviewTab>()
    var externalText: String?
    private var documents: [ReviewTab: UUID] = [:]

    func documentID(_ tab: ReviewTab) -> UUID {
        if let id = documents[tab] { return id }
        let id = UUID()
        documents[tab] = id
        return id
    }

    var savedGroup: WorkspaceProject.Layout.Group {
        .init(tabs: tabs, selected: currentTab, modes: tabs.map { $0 == currentTab ? mode : tabModes[$0] ?? .source }, pinned: tabs.filter(pinned.contains))
    }

    func restore(_ group: WorkspaceProject.Layout.Group) {
        guard tabs.isEmpty else { return }
        for (tab, mode) in zip(group.tabs, group.modes) where !tabs.contains(tab) {
            guard tab.port != 0 || ReviewNode(id: tab.path, dir: false).validPath else { continue }
            tabs.append(tab)
            tabModes[tab] = mode
        }
        pinned = Set(group.pinned ?? []).intersection(tabs)
        sortPins()
        if let tab = group.selected, tabs.contains(tab) { select(tab) }
        else if let tab = tabs.first { select(tab) }
    }

    func syncTree(from other: ReviewStore) {
        children = other.children
        expanded = other.expanded
        collapsed = other.collapsed
        onlyChanges = other.onlyChanges
        if other.base == base {
            changes = other.changes
            previous = other.previous
            directories = other.directories
        }
    }

    func transfer(_ tab: ReviewTab, to other: ReviewStore) {
        guard other !== self, !saving, !other.saving, tabs.contains(tab), !other.tabs.contains(tab) else { return }
        let current = currentTab == tab
        if current, let position = capturePosition?() { positions[file, default: [:]][mode] = position }
        other.browsers[tab] = browsers.removeValue(forKey: tab)
        other.documents[tab] = documentID(tab)
        other.positions[tab.path] = positions[tab.path]
        other.scriptOverrides[tab] = scriptOverrides[tab]
        other.tabModes[tab] = current ? mode : tabModes[tab]
        if current && editing {
            other.drafts[tab] = Draft(original: bytes, text: draft)
        } else {
            other.drafts[tab] = drafts[tab]
        }
        if conflicts.contains(tab) { other.conflicts.insert(tab) }
        if tab.port > 0 { other.routes[tab.port] = routes[tab.port] }
        if current && !loading && !readFailed && mode != .diff && port == 0 && base == other.base {
            let key = ((base == "last" ? "lastFile:" : "read:") + file) as NSString
            other.cache.setObject(bytes as NSData, forKey: key, cost: bytes.count)
        }
        // Hand the document over before detaching the source view. Its teardown
        // must never dispose a moved browser or overwrite the new selection.
        if pinned.contains(tab) { other.pinned.insert(tab) }
        other.activate(tab)
        other.sortPins()
        close([tab], discardingDrafts: true, moving: true)
    }

    func reveal(_ path: String, directory: Bool) async {
        var parent = directory ? path : (path as NSString).deletingLastPathComponent
        while !parent.isEmpty && parent != "/" && parent != "." {
            expanded.insert(parent)
            if children[parent] == nil { try? await list(parent) }
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    func requestLines(_ first: Int?, _ last: Int?) {
        guard let first, first > 0, !binary else { return }
        if !editing, mode != .source, modes.contains(.source) { show(.source) }
        let target = currentTab
        Task {
            await pending?.value
            guard target == currentTab, mode == .source else { return }
            linkedRange = Self.lineRange(in: editing ? draft : source, start: first, end: last ?? first)
            jumpSerial &+= 1
        }
    }

    nonisolated static func lineRange(in text: String, start: Int, end: Int) -> NSRange? {
        guard start > 0 else { return nil }
        let string = text as NSString
        var n = 1, offset = 0
        while offset < string.length && n < start {
            offset = NSMaxRange(string.lineRange(for: NSRange(location: offset, length: 0)))
            n += 1
        }
        guard n == start, offset <= string.length else { return nil }
        let location = offset
        while offset < string.length && n <= max(start, end) {
            offset = NSMaxRange(string.lineRange(for: NSRange(location: offset, length: 0)))
            n += 1
        }
        return NSRange(location: location, length: offset - location)
    }

    var naming: ReviewFileAction?
    var proposedName = ""
    var diff = ReviewDiff("")
    var previous = [String: String]()
    var changes = [String: String]()
    var directories = Set<String>()
    var children = [String: [ReviewNode]]()
    var expanded = Set<String>()
    var collapsed = Set<String>()
    var onlyChanges = false
    var file = ""
    var mode = ReviewMode.source
    var base = "HEAD"
    var snapshot: String?
    var bytes = Data()
    var source = ""
    var draft = ""
    var editing = false
    var saving = false
    var loading = false
    // Keep the last successful render visible during a refresh of this exact document.
    private var rendered: (file: String, mode: ReviewMode, base: String)?
    var refreshingDocument: Bool {
        loading && rendered?.file == file && rendered?.mode == mode && rendered?.base == base
    }
    var readFailed = false
    var error: String?
    var revision = UUID()
    var pending: Task<Void, Never>?
    var port: UInt16 = 0
    let groupID = UUID()
    private(set) var tabs = [ReviewTab]()
    private(set) var pinned = Set<ReviewTab>()

    private func sortPins() {
        tabs = tabs.filter(pinned.contains) + tabs.filter { !pinned.contains($0) }
    }

    func togglePin(_ tab: ReviewTab) {
        guard tabs.contains(tab) else { return }
        if !pinned.insert(tab).inserted { pinned.remove(tab) }
        sortPins()
    }

    func move(_ tab: ReviewTab, relativeTo anchor: ReviewTab, after: Bool) {
        guard !saving else { return }
        tabs.moveTab(tab, relativeTo: anchor, after: after)
        sortPins()
    }

    var currentTab: ReviewTab? { file.isEmpty ? nil : port == 0 ? ReviewTab(file) : ReviewTab(port: port) }
    private var tabModes = [ReviewTab: ReviewMode]()
    private var scriptOverrides = [ReviewTab: Bool]()
    var isHTML: Bool { port == 0 && ["html", "htm"].contains(ext) }
    var scriptsEnabled: Bool {
        get {
            guard let currentTab else { return false }
            return scriptOverrides[currentTab] ?? (isHTML || (port != 0 && project?.canTunnel == true))
        }
        set {
            guard let currentTab else { return }
            scriptOverrides[currentTab] = newValue
        }
    }

    // Keep the exact original for conflict detection. Clean files share the bounded read cache.
    private struct Draft {
        let original: Data
        let text: String
    }
    private var drafts = [ReviewTab: Draft]()
    var hasDrafts: Bool { !drafts.isEmpty || (editing && draft != source) }
    func isDirty(_ tab: ReviewTab) -> Bool {
        tab == currentTab ? editing && draft != source : drafts[tab] != nil
    }
    struct Position: Codable {
        let y: CGFloat
        let highlight: Int?
        let selection: NSRange?
    }
    @ObservationIgnored var positions = [String: [ReviewMode: Position]]()
    var cache = NSCache<NSString, NSData>()
    private var epoch = UUID()
    private var listingGeneration = UUID()
    let initialDirectory: String

    init(remote: ReviewRemote) {
        self.remote = remote
        initialDirectory = remote.root
        cache.totalCostLimit = 12 << 20
    }

    var ext: String { (file as NSString).pathExtension.lowercased() }
    var binary: Bool { ["png", "gif", "jpeg", "jpg", "webp", "heic", "pdf", "bmp"].contains(ext) }
    var tabular: Bool { ext == "csv" || ext == "tsv" }
    var previewable: Bool {
        tabular || binary || ["md", "markdown", "html", "htm", "svg"].contains(ext) || port != 0
    }
    var modes: [ReviewMode] {
        ReviewMode.allCases.filter {
            switch $0 {
            case .source: return !binary && port == 0 && changes[file] != "D"
            case .preview: return previewable && changes[file] != "D"
            case .diff: return changes[file] != nil
            }
        }
    }
    var baseName: String { base == "HEAD" ? String(localized: "Working Tree") : base == "last" ? String(localized: "Last Commit") : String(localized: "Since Checkpoint") }
    var visible: [ReviewNode] {
        var map = children
        if onlyChanges {
            map = [:]
            for name in directories.union(changes.keys) {
                map[(name as NSString).deletingLastPathComponent, default: []].append(
                    .init(id: name, dir: directories.contains(name)))
            }
            map = map.mapValues(ReviewNode.sorted)
        }
        var result = [ReviewNode]()
        func append(_ parent: String) {
            for row in map[parent] ?? [] {
                result.append(row)
                if row.dir && isExpanded(row.id) { append(row.id) }
            }
        }
        append("")
        return result
    }
    func isExpanded(_ path: String) -> Bool {
        onlyChanges ? !collapsed.contains(path) : expanded.contains(path)
    }

    func list(_ folder: String) async throws {
        let generation = listingGeneration, client = remote.client
        let data = try await remote.fetch("list", folder)
        let rows = try await Self.entries(data, folder: folder)
        if generation == listingGeneration && client == remote.client && !Task.isCancelled { children[folder] = rows }
    }

    nonisolated static func entries(_ data: Data, folder: String) async throws -> [ReviewNode] {
        let entries = try JSONDecoder().decode([ReviewNode.Entry].self, from: data)
        return ReviewNode.sorted(
            entries.map {
                .init(id: folder.isEmpty ? $0.name : folder + "/" + $0.name, dir: $0.dir,
                      ignored: $0.ignored ?? false)
            })
    }

    func toggle(_ path: String) {
        if onlyChanges {
            if !collapsed.insert(path).inserted { collapsed.remove(path) }
        } else if expanded.insert(path).inserted {
            if children[path] == nil {
                Task { do { try await list(path) } catch { self.error = error.localizedDescription } }
            }
        } else {
            expanded.remove(path)
        }
    }

    nonisolated static func status(_ data: Data) -> (
        changes: [String: String], previous: [String: String]
    ) {
        var parts = data.split(separator: 0).makeIterator()
        var result = [String: String]()
        var previous = [String: String]()
        while let flag = parts.next(), let name = parts.next() {
            let path = String(decoding: name, as: UTF8.self)
            let status = String(decoding: flag.prefix(1), as: UTF8.self)
            if status == "R", let new = parts.next() {
                let target = String(decoding: new, as: UTF8.self)
                previous[target] = path
                result[target] = "R"
            } else {
                result[path] = status
            }
        }
        return (result, previous)
    }

    private func setStatus(_ status: (changes: [String: String], previous: [String: String])) {
        changes = status.changes
        previous = status.previous
        directories = []
        for name in changes.keys {
            var folder = (name as NSString).deletingLastPathComponent
            while !folder.isEmpty && directories.insert(folder).inserted {
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
    }

    func refresh(base newBase: String? = nil, path: String? = nil, reset: Bool = false, treeOnly: Bool = false) async {
        guard treeOnly || (!editing && !saving), newBase == nil || !hasDrafts else { return }
        let token = UUID()
        epoch = token
        if !treeOnly { pending?.cancel() }
        loading = true
        defer { if epoch == token { loading = false } }
        do {
            let first = project == nil
            if first {
                let project = try JSONDecoder().decode(Project.self, from: await remote.fetch("open"))
                guard token == epoch else { return }
                self.project = project
                remote.root = project.root
            }
            let compare = newBase ?? base
            var status = Self.status(Data())
            if project?.git == true {
                status = Self.status(try await remote.fetch("changes", base: compare))
            }
            guard token == epoch else { return }
            base = compare
            setStatus(status)
            cache.removeAllObjects()
            if reset {
                listingGeneration = UUID()
                // Replace directory listings in place so expanded rows never flash empty.
                children = children.filter { $0.key.isEmpty || expanded.contains($0.key) }
                for folder in expanded.sorted() {
                    guard token == epoch else { return }
                    if (try? await list(folder)) == nil, token == epoch {
                        children[folder] = nil
                        expanded.remove(folder)
                    }
                }
            }
            guard token == epoch else { return }
            if reset || first || children[""] == nil { try await list("") }
            guard token == epoch, !treeOnly else { return }
            if first || newBase != nil { onlyChanges = !changes.isEmpty && path == nil }
            if newBase != nil {
                tabModes.removeAll()
                positions.removeAll()
            }
            if let path {
                let absolute =
                    path.hasPrefix("/")
                    ? path : (initialDirectory.isEmpty ? remote.root : initialDirectory) + "/" + path
                let normalized = (absolute as NSString).standardizingPath
                guard normalized.hasPrefix(remote.root + "/") else { throw ErhuError.server(String(localized: "The path is outside this project.")) }
                open(String(normalized.dropFirst(remote.root.count + 1)), preferDiff: false)
            } else if port != 0 && newBase == nil {
                revision = UUID()
            } else if port == 0 && !file.isEmpty && (newBase == nil || changes[file] != nil) {
                if newBase == nil && modes.contains(mode) {
                    show(mode)
                } else {
                    open(file, preferDiff: true)
                }
            } else if (first || newBase != nil), let row = visible.first(where: { !$0.dir }) {
                open(row.id, preferDiff: onlyChanges)
            } else if newBase != nil, port == 0, !file.isEmpty {
                show(modes.first ?? .source)
            }
        } catch {
            guard token == epoch else { return }
            if case ErhuError.server("服务端未设置 ERHU_WORKSPACE_ROOT") = error {
                self.error = String(localized: "Update the Erhu server to use the current terminal directory automatically. Older versions require ERHU_WORKSPACE_ROOT.")
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    func checkpoint() async {
        do {
            snapshot = try await remote.record(agent: nil, target: workspace?.desk?.session?.voiceTarget).id
            await refresh(base: snapshot)
        } catch { self.error = error.localizedDescription }
    }

    func open(_ path: String, preferDiff: Bool) {
        guard !path.isEmpty else { return }
        activate(ReviewTab(path), preferDiff: preferDiff)
    }

    func openCreatedFile(_ path: String) async {
        // Start new Markdown and HTML files in the editor, not an empty preview.
        tabModes[ReviewTab(path)] = .source
        open(path, preferDiff: false)
        await pending?.value
        guard file == path, port == 0, !readFailed, mode == .source, !editing, bytes.count <= 2 << 20 else { return }
        draft = source
        editing = true
    }

    func dev(_ value: UInt16, route: String = "/") {
        routes[value] = route.hasPrefix("/") ? route : "/"
        activate(ReviewTab(port: value))
        browser?.resume(remote: remote, path: route)
    }

    func select(_ tab: ReviewTab) {
        guard tabs.contains(tab), currentTab != tab else { return }
        activate(tab)
    }

    private func resetDocument() {
        pending?.cancel()
        pending = nil
        epoch = UUID()
        linkedRange = nil
        readFailed = false
        rendered = nil
        editing = false
        draft = ""
        source = ""
        diff = ReviewDiff("")
        loading = false
        bytes = Data()
        file = ""
        port = 0
        mode = .source
        revision = UUID()
    }

    private func activate(_ tab: ReviewTab, preferDiff: Bool? = nil) {
        guard !saving else { return }
        if tab == currentTab {
            guard !editing, port == 0 else { return }
            if preferDiff == true && modes.contains(.diff) {
                show(.diff)
            } else if preferDiff == false && mode == .diff {
                show(modes.contains(.preview) ? .preview : modes.first ?? .source)
            } else {
                show(modes.contains(mode) ? mode : modes.first ?? .source)
            }
            return
        }
        if let current = currentTab {
            if let position = capturePosition?() { positions[file, default: [:]][mode] = position }
            tabModes[current] = mode
            // Only HTML uses the isolated local HTTP server. Script permission
            // for SVG and development servers expires when leaving the tab.
            if !isHTML && port == 0 { scriptOverrides[current] = nil }
            if isDirty(current) { drafts[current] = Draft(original: bytes, text: draft) }
        }
        resetDocument()
        if !tabs.contains(tab) { tabs.append(tab) }
        _ = documentID(tab)
        file = tab.path
        port = tab.port
        if let workspace { workspace.desk?.tools.remember(.document(workspace.id, tab)) }
        if port != 0 {
            mode = .preview
        } else if let edit = drafts.removeValue(forKey: tab) {
            bytes = edit.original
            source = String(decoding: bytes, as: UTF8.self)
            draft = edit.text
            editing = true
        } else if preferDiff == true && modes.contains(.diff) {
            show(.diff)
        } else if let last = tabModes[tab], modes.contains(last), !(preferDiff == false && last == .diff) {
            show(last)
        } else {
            show(modes.contains(.preview) ? .preview : modes.first ?? .source)
        }
    }

    func close(_ targets: Set<ReviewTab>, discardingDrafts: Bool = false, moving: Bool = false) {
        guard !saving, discardingDrafts || !targets.contains(where: isDirty) else { return }
        let active = currentTab
        let next = active.flatMap { tab -> ReviewTab? in
            guard let index = tabs.firstIndex(of: tab), targets.contains(tab) else { return nil }
            return tabs[index...].first { !targets.contains($0) } ?? tabs[..<index].last { !targets.contains($0) }
        }
        tabs.removeAll { targets.contains($0) }
        for tab in targets {
            pinned.remove(tab)
            browsers.removeValue(forKey: tab)?.stop()
            documents[tab] = nil
            conflicts.remove(tab)
            if tab.port != 0 { routes[tab.port] = nil }
            tabModes[tab] = nil
            scriptOverrides[tab] = nil
            drafts[tab] = nil
            if tab.port == 0 { positions[tab.path] = nil }
        }
        if let active, targets.contains(active) {
            resetDocument()
            if let next { select(next) }
        }
        if !moving { workspace?.collapse(self) }
    }

    func deletionError(for row: ReviewNode) -> String? {
        guard project?.canDelete == true else {
            return String(localized: "Update the Erhu server and reopen Code Review to delete files and folders.")
        }
        guard base != "last", row.validPath else {
            return String(localized: "This item can’t be deleted.")
        }
        if (workspace?.all ?? [self]).contains(where: { group in
            group.tabs.contains(where: { $0.port == 0 && row.contains($0.path) && group.isDirty($0) })
        }) {
            return String(localized: "Save or discard unsaved changes in this item before deleting it.")
        }
        return nil
    }

    func delete(_ row: ReviewNode) async {
        guard !saving else { return }
        if let reason = deletionError(for: row) { error = reason; return }
        saving = true
        do {
            _ = try await remote.fetch("delete", row.id, base: base, dir: row.dir)
        } catch {
            // A timeout or a partial directory deletion needs a fresh listing.
            await refresh(reset: true, treeOnly: true)
            saving = false
            self.error = error.localizedDescription
            return
        }
        await refresh(reset: row.name == ".gitignore", treeOnly: true)
        saving = false
        for group in workspace?.all ?? [self] { group.didDelete(row) }
    }

    func didMove(_ row: ReviewNode, to destination: String) {
        func moved(_ path: String) -> String {
            row.contains(path) ? destination + path.dropFirst(row.id.count) : path
        }
        if port == 0 && row.contains(file) {
            pending?.cancel()
            rendered = nil
            file = moved(file)
        }
        for (index, tab) in tabs.enumerated() where tab.port == 0 && row.contains(tab.path) {
            let next = ReviewTab(moved(tab.path))
            tabs[index] = next
            if pinned.remove(tab) != nil { pinned.insert(next) }
            browsers.removeValue(forKey: tab)?.stop()
            documents[next] = documents.removeValue(forKey: tab)
            if conflicts.remove(tab) != nil { conflicts.insert(next) }
            tabModes[next] = tabModes.removeValue(forKey: tab)
            drafts[next] = drafts.removeValue(forKey: tab)
            scriptOverrides[next] = scriptOverrides.removeValue(forKey: tab)
            positions[next.path] = positions.removeValue(forKey: tab.path)
        }
        if let item = clipboard, row.contains(item.row.id) {
            clipboard?.row = ReviewNode(id: moved(item.row.id), dir: item.row.dir)
        }
        expanded = Set(expanded.map(moved))
        collapsed = Set(collapsed.map(moved))
        cache.removeAllObjects()
    }

    func didDelete(_ row: ReviewNode) {
        if let item = clipboard, row.contains(item.row.id) { clipboard = nil }
        listingGeneration = UUID()
        let parent = (row.id as NSString).deletingLastPathComponent
        children[parent]?.removeAll { $0.id == row.id }
        if row.dir {
            children = children.filter { !row.contains($0.key) }
            expanded = expanded.filter { !row.contains($0) }
            collapsed = collapsed.filter { !row.contains($0) }
        }
        cache.removeAllObjects()
        close(Set(tabs.filter { $0.port == 0 && row.contains($0.path) }))
    }

    func show(_ value: ReviewMode) { show(value, silent: false) }

    func show(_ value: ReviewMode, silent: Bool) {
        guard !editing, port == 0, !file.isEmpty else { return }
        pending?.cancel()
        epoch = UUID()
        readFailed = false
        mode = value
        loading = true
        if !refreshingDocument {
            rendered = nil
            source = ""
            bytes = Data()
        }
        let path = file
        let op = value == .diff && changes[path] != "U" ? "diff" : base == "last" ? "lastFile" : "read"
        let key = (op + ":" + path) as NSString
        pending = Task {
            do {
                let data: Data
                if let cached = cache.object(forKey: key) {
                    data = cached as Data
                } else {
                    data = try await remote.fetch(op, path, base: base, previous: previous[path] ?? "")
                }
                try Task.checkCancellation()
                if op != "diff" { cache.setObject(data as NSData, forKey: key, cost: data.count) }
                if value == .diff && binary && op == "read" {
                    let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                    source = String(localized: "New binary file · \(size)")
                    diff = ReviewDiff("")
                } else if value != .preview || !binary {
                    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                        throw ErhuError.server(String(localized: "Couldn’t open the file as UTF-8 text."))
                    }
                    if value == .diff {
                        guard data.count < 3 << 20 else { throw ErhuError.server(String(localized: "The diff exceeds 3 MiB. Switch to Source to view the file.")) }
                        let task = Task.detached { ReviewDiff(text, untracked: op != "diff") }
                        let result = await withTaskCancellationHandler {
                            await task.value
                        } onCancel: {
                            task.cancel()
                        }
                        try Task.checkCancellation()
                        diff = result
                        source = result.display
                    } else {
                        source = text
                    }
                }
                let needsRender = !refreshingDocument || bytes != data || value == .preview
                bytes = data
                rendered = (path, value, base)
                if needsRender { revision = UUID() }
            } catch {
                if Task.isCancelled { return }
                rendered = nil
                readFailed = true
                if !silent { self.error = error.localizedDescription }
            }
            loading = false
        }
    }

    func save() async {
        guard editing, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let text = draft
            guard text.utf8.count <= 2 << 20 else { throw ErhuError.server(String(localized: "The edited file exceeds 2 MiB.")) }
            _ = try await remote.fetch("save", file, original: bytes, replacement: Data(text.utf8))
            editing = draft != text
            if let currentTab { conflicts.remove(currentTab) }
            bytes = Data(text.utf8)
            cache.removeAllObjects()
            source = text
            saving = false
            await refresh(reset: (file as NSString).lastPathComponent == ".gitignore")
        } catch { self.error = error.localizedDescription }
    }
}

extension ReviewStore {
    func apply(_ event: WorkspaceWatchEvent, listFolders: Bool) async {
        let client = remote.client, selectedBase = base
        func valid() -> Bool { !Task.isCancelled && client == remote.client && selectedBase == base }
        if listFolders {
            if project?.git == true, let data = try? await remote.fetch("changes", base: base), valid() {
                setStatus(Self.status(data))
            }
            for folder in event.folders(expanded).sorted() {
                guard valid() else { return }
                try? await list(folder)
            }
        }
        guard valid() else { return }
        if event.overflow || event.paths.isEmpty { cache.removeAllObjects() }
        for path in event.paths {
            cache.removeObject(forKey: ("read:" + path) as NSString)
            cache.removeObject(forKey: ("lastFile:" + path) as NSString)
        }
        for tab in tabs where isDirty(tab) && event.affects(tab.path) {
            let original = tab == currentTab ? bytes : drafts[tab]?.original
            let disk = try? await remote.fetch("read", tab.path)
            guard valid() else { return }
            if isDirty(tab), disk != original { conflicts.insert(tab) }
            else { conflicts.remove(tab) }
        }
        guard !saving, !loading, !file.isEmpty, port == 0, !editing, valid(),
              event.affects(file) || mode == .diff && event.git else { return }
        if isHTML && mode == .preview { browser?.refresh(remote) }
        show(modes.contains(mode) ? mode : modes.first ?? .source, silent: true)
    }

    func compareExternal() async {
        let tab = currentTab
        do {
            let data = try await remote.fetch("read", file)
            guard tab == currentTab, editing else { return }
            externalText = String(decoding: data, as: UTF8.self)
        } catch { self.error = error.localizedDescription }
    }
}
