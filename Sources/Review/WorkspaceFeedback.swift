import SwiftUI

/// Code and page selections travel together, but never follow a changed keyboard target.
@MainActor @Observable
final class WorkspaceFeedback {
    // SwiftUI can read a toggle again while dismissing its sheet. Bind controls
    // to stable objects, never to a removed array index.
    @Observable final class Item: Identifiable {
        let id = UUID()
        let excerpt: String
        var details: String?
        var includeDetails = false
        var comment = ""
        var text: String { includeDetails ? details ?? excerpt : excerpt }
        var image: Data?
        var attach = false
        var path: String?

        init(excerpt: String, details: String?, image: Data?) {
            self.excerpt = excerpt
            self.details = details
            self.image = image
        }
    }

    private(set) var awaitingEditor = false

    var target: VoiceTarget?
    var items: [Item] = []
    var visible = false
    var preparing = false
    var error: String?

    func add(_ excerpt: String, details: String? = nil, image: Data? = nil, to recipient: VoiceTarget?) {
        guard !preparing, !awaitingEditor else { return }
        guard let recipient, items.isEmpty || target == recipient else {
            error = String(localized: "Switch back to the original terminal or finish the current draft first.")
            visible = true
            return
        }
        target = recipient
        error = nil
        items.append(Item(excerpt: excerpt, details: details, image: image))
        visible = true
    }

    func addSelection(_ group: ReviewStore, to recipient: VoiceTarget?) {
        guard let position = group.capturePosition?() else {
            group.error = String(localized: "Select a line in the document first.")
            return
        }
        let selected = position.selection ?? NSRange(location: NSNotFound, length: 0)
        let range = selected.length == 0 ? NSRange(location: position.highlight ?? selected.location, length: 0) : selected
        let text = group.editing ? group.draft : group.source
        guard let snippet = Self.snippet(text, selection: range, path: group.file,
                                         diff: group.mode == .diff ? group.diff : nil) else {
            group.error = String(localized: "Select a line in the document first.")
            return
        }
        add(snippet, to: recipient)
    }

    static func snippet(_ text: String, selection: NSRange, path: String, diff: ReviewDiff?) -> String? {
        let string = text as NSString
        guard string.length > 0, selection.location >= 0, selection.location < string.length,
              selection.length <= string.length - selection.location else { return nil }
        let lines = string.lineRange(for: selection)
        let body = string.substring(with: lines).trimmingCharacters(in: .newlines)
        let location: String
        if let diff {
            let rows = diff.rows.filter { NSIntersectionRange(lines, $0.line).length > 0 }
            let numbers = rows.compactMap(\.newLine)
            let values = numbers.isEmpty ? rows.compactMap(\.oldLine) : numbers
            location = (numbers.isEmpty ? "original " : "") + lineLabel(values.first, values.last)
        } else {
            let start = string.substring(to: lines.location).reduce(1) { $1.isNewline ? $0 + 1 : $0 }
            let end = body.reduce(start) { $1.isNewline ? $0 + 1 : $0 }
            location = lineLabel(start, end)
        }
        return "\(path) \(location)\n" + String(body.prefix(2000))
    }

    private static func lineLabel(_ first: Int?, _ last: Int?) -> String {
        guard let first, let last else { return "Diff" }
        return first == last ? "L\(first)" : "L\(first)–L\(last)"
    }

    var prompt: String {
        items.enumerated().map { index, item in
            var lines = ["[\(index + 1)] " + item.text]
            if !item.comment.isEmpty { lines.append(item.comment) }
            if item.attach, let path = item.path { lines.append(path) }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    func compose(session: TerminalSession, voice: VoiceInput) async {
        guard !preparing, !items.isEmpty, let target, session.voiceTarget == target,
              voice.phase == .idle || (voice.phase == .minimized && voice.target == target) else { return }
        preparing = true
        defer { preparing = false }
        do {
            for item in items where item.attach && item.path == nil {
                guard let image = item.image else { continue }
                item.path = try await session.feedbackImage(image, to: target)
            }
            guard target == session.voiceTarget else { throw ErhuError.disconnected }
            // Present the editor only after the notes sheet has finished dismissing.
            awaitingEditor = true
            visible = false
        } catch { self.error = error.localizedDescription }
    }

    func finishDismissal(session: TerminalSession, voice: VoiceInput) {
        guard awaitingEditor, let target else { return }
        awaitingEditor = false
        guard session.voiceTarget == target else { visible = true; return }
        if voice.phase == .idle {
            voice.recover(prompt, target: target)
        } else if voice.phase == .minimized, voice.target == target {
            voice.text += "\n\n" + prompt
            voice.selection = NSRange(location: voice.text.utf16.count, length: 0)
            voice.restore()
        } else { visible = true; return }
        items.removeAll()
        self.target = nil
        error = nil
    }
}

struct FeedbackSheet: View {
    @Bindable var board: WorkspaceFeedback
    let voice: VoiceInput
    let session: TerminalSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review Notes").font(.headline)
                Spacer()
                Button("Done") { board.visible = false }
            }
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(board.items) { item in
                        @Bindable var item = item
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top) {
                                Text(verbatim: item.text).font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                Button("Remove", systemImage: "xmark.circle.fill", role: .destructive) {
                                    board.items.removeAll { $0.id == item.id }
                                    if board.items.isEmpty { board.target = nil; board.visible = false }
                                }.labelStyle(.iconOnly).buttonStyle(.plain)
                            }
                            if item.details != nil {
                                Toggle("Include layout and style details", isOn: $item.includeDetails)
                            }
                            if let image = item.image {
                                #if os(macOS)
                                if let shot = NSImage(data: image) {
                                    Image(nsImage: shot).resizable().scaledToFit()
                                        .frame(maxWidth: shot.size.width, maxHeight: 130)
                                }
                                #else
                                if let shot = UIImage(data: image) {
                                    Image(uiImage: shot).resizable().scaledToFit()
                                        .frame(maxWidth: shot.size.width, maxHeight: 130)
                                }
                                #endif
                                Toggle("Upload this screenshot with the draft", isOn: $item.attach)
                            }
                            TextField("What should change?", text: $item.comment, axis: .vertical)
                                .textFieldStyle(.roundedBorder).lineLimit(1...5)
                        }
                        .padding(12).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            if let error = board.error { Text(error).foregroundStyle(.orange).font(.callout) }
            if board.target != session.voiceTarget {
                Text("Return to the original terminal to insert these notes.").foregroundStyle(.orange)
            } else if voice.phase != .idle && !(voice.phase == .minimized && voice.target == board.target) {
                Text("Finish your open voice draft first.").foregroundStyle(.orange)
            }
            HStack {
                Button("Copy", systemImage: "doc.on.doc") { TerminalSession.copyText(board.prompt) }
                    .workspaceButtonStyle()
                Spacer()
                if board.preparing { ProgressView().controlSize(.small) }
                Button {
                    Task { await board.compose(session: session, voice: voice) }
                } label: {
                    if board.items.contains(where: { $0.attach }) { Label("Upload & Edit", systemImage: "arrow.up.circle") }
                    else { Label("Edit Draft", systemImage: "square.and.pencil") }
                }.workspaceButtonStyle(prominent: true)
                .disabled(board.items.isEmpty || board.target != session.voiceTarget ||
                          (voice.phase != .idle && !(voice.phase == .minimized && voice.target == board.target)))
            }
        }
        .padding(18).interactiveDismissDisabled(board.preparing).disabled(board.preparing)
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 520, minHeight: 350, idealHeight: 530)
        #endif
        .preferredColorScheme(.dark)
    }
}
