import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class WorkspaceTransfers {
    enum Direction {
        case download(String)
        case upload(String)
    }
    var picker = false
    var direction = Direction.upload("")
    var progress: String?
    var replacement: URL?
    weak var store: ReviewStore?
    @ObservationIgnored private var work: Task<Void, Never>?

    func choose(_ direction: Direction, in group: ReviewStore) {
        guard progress == nil else { return }
        self.direction = direction
        store = group
        picker = true
    }

    func cancel() {
        work?.cancel()
    }

    func start(_ url: URL, replace: Bool = false) {
        guard #available(macOS 26, iOS 26, *), let store, progress == nil else { return }
        let remote = store.remote
        let action = direction
        progress = url.lastPathComponent
        work = Task {
            defer { progress = nil; work = nil }
            let report: FileTransfer.Progress = { text in
                Task { @MainActor in if self.work != nil { self.progress = text } }
            }
            do {
                switch action {
                case .download(let path):
                    try await FileTransfer.downloadWorkspace(path: path, into: url, remote: remote, progress: report)
                case .upload(let folder):
                    let target = ReviewNode(id: folder.isEmpty ? url.lastPathComponent : folder + "/" + url.lastPathComponent, dir: true)
                    guard !(store.workspace?.all ?? [store]).contains(where: { group in
                        group.tabs.contains { target.contains($0.path) && group.isDirty($0) }
                    }) else { throw ErhuError.server(String(localized: "Save your changes before replacing this file.")) }
                    if !replace {
                        try await store.list(folder)
                        try Task.checkCancellation()
                        if store.children[folder]?.contains(where: { $0.id == target.id }) == true {
                            replacement = url
                            return
                        }
                    }
                    try await FileTransfer.uploadWorkspace(item: url, intoDirectory: folder, overwrite: replace,
                                                           remote: remote, progress: report)
                    try await store.list(folder)
                    if !folder.isEmpty { store.expanded.insert(folder) }
                }
            } catch {
                if !Task.isCancelled { store.error = error.localizedDescription }
            }
        }
    }
}

struct TransferControls: ViewModifier {
    let transfer: WorkspaceTransfers
    var standalone: ReviewStore? = nil

    // Only the initiating window owns the picker, progress, and overwrite alert.
    private var active: Bool {
        guard let store = transfer.store else { return false }
        if let standalone { return standalone === store }
        return store.workspace?.detached.contains(where: { $0 === store }) != true
    }

    private var types: [UTType] {
        if case .download = transfer.direction { return [.folder] }
        return [.item]
    }

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: Binding(
                get: { active && transfer.picker }, set: { if active { transfer.picker = $0 } }
            ), allowedContentTypes: types) { result in
                switch result {
                case .success(let url): transfer.start(url)
                case .failure(let error): transfer.store?.error = error.localizedDescription
                }
            }
            .confirmationDialog("Replace this item on the server?", isPresented: Binding(
                get: { active && transfer.replacement != nil }, set: { if active && !$0 { transfer.replacement = nil } }
            ), titleVisibility: .visible, presenting: transfer.replacement) { url in
                Button("Replace", role: .destructive) { transfer.start(url, replace: true) }
            } message: { url in Text(url.lastPathComponent) }
            .overlay(alignment: .bottom) {
                if active, let text = transfer.progress {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(text).font(.callout).lineLimit(1).truncationMode(.middle)
                        Button("Cancel") { transfer.cancel() }
                    }.padding(10).background(.regularMaterial, in: Capsule()).padding(12)
                }
            }
    }
}

extension View {
    func receiveFiles(_ group: ReviewStore, folder: String) -> some View {
        dropDestination(for: URL.self) { items, _ in
            guard let project = group.workspace, group.project?.canTransfer == true,
                  group.base != "last", let file = items.first, items.count == 1, file.isFileURL,
                  project.transfer.progress == nil else { return false }
            project.transfer.store = group
            project.transfer.direction = .upload(folder)
            project.transfer.start(file)
            return true
        }
    }
}
