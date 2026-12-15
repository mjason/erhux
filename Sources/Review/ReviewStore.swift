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
    }

    func fetch(
        _ op: String, _ path: String = "", base: String = "HEAD",
        port: UInt16 = 0, previous: String = "", original: Data = Data(), replacement: Data = Data()
    ) async throws -> Data {
        guard #available(macOS 26, iOS 26, *) else { throw ErhuError.server("代码审阅需要系统 26 或更新版本") }
        let request = Request(
            client: client, op: op, cwd: root, path: path, base: base, previous: previous, original: original.count,
            port: port)
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try Task.checkCancellation()
                let tunnel = profile.makeTunnel()
                defer { withExtendedLifetime(tunnel) {} }
                let stream = try await ErhuOperationStream(tunnel.openStream())
                let header = try JSONEncoder().encode(request)
                try await stream.send(.workspace, token + header, finish: op != "save")
                if op == "save" {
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
                try await Task.sleep(for: .seconds(45))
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
    }
    let id: String
    let dir: Bool
    var name: String { (id as NSString).lastPathComponent }
    var depth: Int { id.filter { $0 == "/" }.count }

    static func sorted(_ rows: [Self]) -> [Self] {
        rows.sorted {
            $0.dir == $1.dir ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.dir
        }
    }
}

enum ReviewMode: String, CaseIterable {
    case source = "源码"
    case preview = "预览"
    case diff = "差异"
}

@MainActor @Observable
final class ReviewStore {
    struct Project: Decodable {
        let root, branch: String
        let git: Bool
    }
    var remote: ReviewRemote
    var project: Project?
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
    var recent = [String]()
    @ObservationIgnored var offsets = [String: CGFloat]()
    var cache = NSCache<NSString, NSData>()
    private var epoch = UUID()
    let initialDirectory: String

    init(remote: ReviewRemote) {
        self.remote = remote
        initialDirectory = remote.root
        cache.totalCostLimit = 12 << 20
    }

    var ext: String { (file as NSString).pathExtension.lowercased() }
    var binary: Bool { ["png", "gif", "jpeg", "jpg", "webp", "heic", "pdf", "bmp"].contains(ext) }
    var previewable: Bool {
        binary || ["md", "markdown", "html", "htm", "svg"].contains(ext) || port != 0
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
    var baseName: String { base == "HEAD" ? "工作区" : base == "last" ? "上次提交" : "本轮修改" }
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
        let data = try await remote.fetch("list", folder)
        children[folder] = try await Self.entries(data, folder: folder)
    }

    private nonisolated static func entries(_ data: Data, folder: String) async throws -> [ReviewNode] {
        let entries = try JSONDecoder().decode([ReviewNode.Entry].self, from: data)
        return ReviewNode.sorted(
            entries.map { .init(id: folder.isEmpty ? $0.name : folder + "/" + $0.name, dir: $0.dir) })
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

    func refresh(base newBase: String? = nil, path: String? = nil, reset: Bool = false) async {
        guard !editing else { return }
        let token = UUID()
        epoch = token
        pending?.cancel()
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
            changes = status.changes
            previous = status.previous
            directories = []
            for name in changes.keys {
                var folder = (name as NSString).deletingLastPathComponent
                while !folder.isEmpty && directories.insert(folder).inserted {
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
            cache.removeAllObjects()
            if reset {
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
            guard token == epoch else { return }
            if first || newBase != nil { onlyChanges = !changes.isEmpty && path == nil }
            if newBase != nil { port = 0 }
            if let path {
                let absolute =
                    path.hasPrefix("/")
                    ? path : (initialDirectory.isEmpty ? remote.root : initialDirectory) + "/" + path
                let normalized = (absolute as NSString).standardizingPath
                guard normalized.hasPrefix(remote.root + "/") else { throw ErhuError.server("路径不在项目内") }
                open(String(normalized.dropFirst(remote.root.count + 1)), preferDiff: false)
            } else if port != 0 && newBase == nil {
                revision = UUID()
            } else if !file.isEmpty && (newBase == nil || changes[file] != nil) {
                if newBase == nil && modes.contains(mode) {
                    show(mode)
                } else {
                    open(file, preferDiff: true)
                }
            } else if let first = visible.first(where: { !$0.dir }) {
                open(first.id, preferDiff: onlyChanges)
            } else {
                file = ""
            }
        } catch {
            guard token == epoch else { return }
            if case ErhuError.server("服务端未设置 ERHU_WORKSPACE_ROOT") = error {
                self.error = "请升级 Erhu 服务端以自动使用当前终端目录。旧版需设置 ERHU_WORKSPACE_ROOT。"
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    func checkpoint() async {
        do {
            let data = try await remote.fetch("snapshot")
            snapshot = String(decoding: data, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            await refresh(base: snapshot)
        } catch { self.error = error.localizedDescription }
    }

    func open(_ path: String, preferDiff: Bool) {
        guard !editing else { return }
        port = 0
        file = path
        recent = [path] + recent.filter { $0 != path }.prefix(11)
        show(
            preferDiff && modes.contains(.diff)
                ? .diff : modes.contains(.preview) ? .preview : modes.first ?? .source)
    }

    func dev(_ value: UInt16) {
        pending?.cancel()
        epoch = UUID()
        readFailed = false
        rendered = nil
        port = value
        file = "localhost:\(value)"
        mode = .preview
        loading = false
        bytes = Data()
        revision = UUID()
    }

    func show(_ value: ReviewMode) {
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
                    source =
                        "新增二进制文件 · "
                        + ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                    diff = ReviewDiff("")
                } else if value != .preview || !binary {
                    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                        throw ErhuError.server("无法按 UTF-8 文本打开")
                    }
                    if value == .diff {
                        guard data.count < 3 << 20 else { throw ErhuError.server("差异超过 3 MiB，请切换到源码查看。") }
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
                self.error = error.localizedDescription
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
            guard text.utf8.count <= 2 << 20 else { throw ErhuError.server("编辑内容超过 2 MiB") }
            _ = try await remote.fetch("save", file, original: bytes, replacement: Data(text.utf8))
            editing = false
            source = text
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
}
