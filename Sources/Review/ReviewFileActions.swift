import SwiftUI

struct ReviewClipboard {
    var row: ReviewNode
    let cut: Bool
}

enum ReviewFileAction {
    case create(in: String, directory: Bool)
    case rename(ReviewNode)
    case duplicate(ReviewNode)
    case paste(ReviewClipboard, into: String)

    var source: ReviewNode? {
        switch self {
        case .create: nil
        case .rename(let row), .duplicate(let row): row
        case .paste(let item, _): item.row
        }
    }

    var folder: String {
        switch self {
        case .create(let path, _), .paste(_, let path): path
        case .rename(let row), .duplicate(let row): row.parent
        }
    }

    var operation: String {
        switch self {
        case .create: "create"
        case .rename: "move"
        case .duplicate: "copy"
        case .paste(let item, _): item.cut ? "move" : "copy"
        }
    }

    var title: String {
        switch self {
        case .create(_, let directory): directory ? String(localized: "New Folder") : String(localized: "New File")
        case .rename: String(localized: "Rename")
        case .duplicate: String(localized: "Duplicate")
        case .paste: String(localized: "Paste with a Different Name")
        }
    }

    var confirm: String {
        switch self {
        case .create: String(localized: "Create")
        case .paste: String(localized: "Paste")
        default: title
        }
    }

    func destination(_ name: String) -> ReviewNode {
        let directory: Bool
        if case .create(_, let dir) = self { directory = dir }
        else { directory = source?.dir == true }
        return ReviewNode(id: folder.isEmpty ? name : folder + "/" + name, dir: directory)
    }

    func suggestedName(occupied: Set<String>) -> String {
        guard let source else { return "" }
        if case .rename = self { return source.name }
        let ext = source.dir ? "" : (source.name as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let stem = String(source.name.dropLast(suffix.count))
        let copy = String(localized: "\(stem) copy")
        var candidate = copy + suffix
        var index = 2
        while occupied.contains(candidate) {
            candidate = copy + " \(index)" + suffix
            index += 1
        }
        return candidate
    }
}

extension ReviewNode {
    var parent: String { (id as NSString).deletingLastPathComponent }
    var validPath: Bool {
        id.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { Self.validName(String($0)) }
    }

    static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        name != "." && name != ".." && name.lowercased() != ".git" &&
        !name.contains("/") && !name.contains("\0")
    }
}

extension ReviewStore {
    var canManageFiles: Bool { base != "last" && project?.canManageFiles == true }

    func prompt(_ action: ReviewFileAction) {
        guard canManageFiles, !saving else { return }
        proposedName = action.suggestedName(occupied: Set(children[action.folder, default: []].map(\.name)))
        naming = action
    }

    func isCut(_ row: ReviewNode) -> Bool {
        guard let clipboard, clipboard.cut else { return false }
        return clipboard.row.contains(row.id)
    }

    func paste(into folder: String) async {
        guard let clipboard, canManageFiles, !saving else { return }
        let row = clipboard.row
        if clipboard.cut && folder == row.parent { self.clipboard = nil; return }
        guard !row.contains(folder) else {
            error = String(localized: "A folder can’t be placed inside itself.")
            return
        }
        let action = ReviewFileAction.paste(clipboard, into: folder)
        saving = true
        do {
            try await list(folder)
        } catch {
            saving = false
            self.error = error.localizedDescription
            return
        }
        saving = false
        if children[folder]?.contains(where: { $0.name == row.name }) == true {
            prompt(action)
        } else {
            await perform(action, name: row.name)
        }
    }

    func perform(_ action: ReviewFileAction, name: String) async {
        let target = action.destination(name)
        guard canManageFiles, !saving, ReviewNode.validName(name), target.validPath,
              action.source?.validPath != false, action.source?.contains(target.id) != true else { return }
        if (workspace?.all ?? [self]).contains(where: { group in group.tabs.contains { $0.port == 0 && target.contains($0.path) } }) {
            error = String(localized: "Close the tabs at the destination or choose another name.")
            return
        }
        saving = true
        do {
            let source = action.source
            _ = try await remote.fetch(action.operation, source?.id ?? target.id, base: base, dir: target.dir,
                                       destination: source == nil ? nil : target.id)
        } catch {
            await refresh(reset: true, treeOnly: true)
            saving = false
            self.error = error.localizedDescription
            return
        }
        let moving = action.operation == "move" ? action.source : nil
        let reload = port == 0 && moving?.contains(file) == true && !editing
        if let moving {
            for group in workspace?.all ?? [self] {
                group.didMove(moving, to: target.id)
                if group !== self, group.port == 0, target.contains(group.file), !group.editing { group.show(group.mode) }
            }
        }
        if case .paste(let item, _) = action, item.cut { clipboard = nil }
        if case .create(_, true) = action { expanded.insert(target.id) }
        var parent = target.parent
        while !parent.isEmpty {
            expanded.insert(parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
        await refresh(reset: true, treeOnly: true)
        saving = false
        if reload {
            show(modes.contains(mode) ? mode : modes.first ?? .source)
        } else if case .create(_, false) = action {
            await openCreatedFile(target.id)
        }
    }
}

struct ReviewFileActions: View {
    let store: ReviewStore
    let row: ReviewNode?

    var body: some View {
        let folder = row.map { $0.dir ? $0.id : $0.parent } ?? ""
        if let project = store.workspace, store.base != "last" {
            Section {
                if store.project?.canTransfer == true {
                    if let row {
                        Button("Download…", systemImage: "arrow.down.circle") {
                            project.transfer.choose(.download(row.id), in: store)
                        }
                    }
                    if row?.dir != false {
                        Button("Upload…", systemImage: "arrow.up.circle") {
                            project.transfer.choose(.upload(folder), in: store)
                        }
                    }
                }
                if let row, let desk = project.desk, let session = desk.session, let target = session.voiceTarget {
                    Button("Insert Path in Terminal", systemImage: "terminal") {
                        guard desk.session === session, session.voiceTarget == target, let path = store.project?.absolutePath(for: row.id),
                              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return }
                        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
                        session.terminal.pasteText("'\(escaped)' ")
                        desk.terminal()
                    }
                }
                if let row, store.project?.canPreview == true,
                   row.dir || ["html", "htm"].contains((row.name as NSString).pathExtension.lowercased()) {
                    Button("Preview Site", systemImage: "globe") {
                        let group = project.openFile(row.dir ? row.id + "/index.html" : row.id, diff: false)
                        if !group.editing { group.show(.preview) }
                    }
                }
            }
        }
        if store.canManageFiles {
            if row?.dir != false {
                Section {
                    Button("New File…", systemImage: "doc.badge.plus") { store.prompt(.create(in: folder, directory: false)) }
                    Button("New Folder…", systemImage: "folder.badge.plus") { store.prompt(.create(in: folder, directory: true)) }
                }
            }
            Section {
                if let row {
                    Button("Rename…", systemImage: "pencil") { store.prompt(.rename(row)) }
                    Button("Duplicate…", systemImage: "plus.square.on.square") { store.prompt(.duplicate(row)) }
                    Button("Cut", systemImage: "scissors") { store.clipboard = ReviewClipboard(row: row, cut: true) }
                    Button("Copy", systemImage: "doc.on.doc") { store.clipboard = ReviewClipboard(row: row, cut: false) }
                }
                if let item = store.clipboard {
                    Button("Paste", systemImage: "doc.on.clipboard") { Task { await store.paste(into: folder) } }
                        .disabled(item.row.contains(folder))
                    if item.cut {
                        Button("Cancel Cut", systemImage: "xmark.circle") { store.clipboard = nil }
                    }
                }
            }
        }
    }
}
