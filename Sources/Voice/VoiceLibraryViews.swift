import SwiftUI

struct VocabularySettings: View {
    @Binding var words: String
    @Binding var automatic: [VoiceTerm]
    @Binding var learn: Bool
    @Binding var context: Bool
    @Binding var history: Bool
    let library: VoiceLibrary

    var body: some View {
        Section("Personal Dictionary") {
            Text("Paste one term per line, or use an alias such as Johnny Beat => JohnnyBT. Up to 200 entries.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $words)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .scrollContentBackground(.hidden)
                .frame(height: 128)
                .padding(6)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("Personal Dictionary")
            Text("Doubao receives vocabulary as recognition hints. Cleanup sends matching terms to the configured API. Keep secrets out of your dictionary.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Learn Repeated Corrections", isOn: $learn)
            Text("Learn a spelling after the same correction in two drafts you copy or insert. Turn off learning to clear pending corrections.")
                .font(.caption).foregroundStyle(.secondary)
            if !automatic.isEmpty {
                DisclosureGroup("Learned Words") {
                    ForEach(automatic) { term in
                        HStack {
                            Text(verbatim: term.line).lineLimit(2)
                            Spacer()
                            Button {
                                words += (words.isEmpty || words.hasSuffix("\n") ? "" : "\n") + term.line
                                automatic.removeAll { $0 == term }
                            } label: { Label("Edit", systemImage: "pencil") }
                            Button(role: .destructive) {
                                automatic.removeAll { $0 == term }
                            } label: { Label("Delete", systemImage: "trash") }
                        }
                        .labelStyle(.iconOnly).workspaceButtonStyle()
                    }
                }
            }
            DisclosureGroup("Built-in Coding Terms") {
                Text(verbatim: VoiceTerm.builtins.map(\.line).joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        Section("Project Vocabulary") {
            Toggle("Use Project Terms", isOn: $context)
            Text("In Coding Assistant mode, use names from the active project, opened files and declarations. Doubao receives the short list and cleanup receives matches. No source lines or terminal output are included.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Dictation History") {
            Toggle("Keep Recent Dictations", isOn: $history)
            Text("Keep up to 20 transcripts and cleanup results on this device. No audio. Open history from the terminal menu. Turning this off and saving clears history.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let time = library.timing {
            Section("Last Dictation") {
                LabeledContent("Microphone Start", value: "\(time.start) ms")
                LabeledContent("Final Transcript", value: "\(time.final) ms")
                LabeledContent("Text Cleanup", value: "\(time.cleanup) ms")
            }
        }
    }
}

struct VoiceHistoryView: View {
    let voice: VoiceInput
    let session: TerminalSession
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var copied: UUID?

    var body: some View {
        NavigationStack {
            List {
                ForEach(voice.library.history) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: item.result).lineLimit(5).textSelection(.enabled)
                        if item.raw != item.result {
                            DisclosureGroup("Original Transcript") {
                                Text(verbatim: item.raw).textSelection(.enabled)
                                Button("Copy Original") { TerminalSession.copyText(item.raw) }
                            }
                        }
                        HStack {
                            Button("Open Draft", systemImage: "square.and.pencil") { open(item, retry: false) }
                                .disabled(voice.phase != .idle)
                            Spacer()
                            Button {
                                TerminalSession.copyText(item.result)
                                copied = item.id
                            } label: { Label("Copy", systemImage: copied == item.id ? "checkmark" : "doc.on.doc") }
                                .labelStyle(.iconOnly).help("Copy")
                            if voice.canRetry {
                                Button { open(item, retry: true) } label: {
                                    Label("Retry Cleanup", systemImage: "arrow.clockwise")
                                }
                                .disabled(voice.phase != .idle).labelStyle(.iconOnly).help("Retry Cleanup")
                            }
                            Button(role: .destructive) { voice.library.delete(item) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .labelStyle(.iconOnly).help("Delete")
                        }
                        .workspaceButtonStyle()
                    }
                    .padding(.vertical, 6)
                }
            }
            .overlay {
                if voice.library.history.isEmpty {
                    ContentUnavailableView("No Dictations", systemImage: "waveform")
                }
            }
            .navigationTitle("Dictation History")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear History", role: .destructive) { confirmClear = true }
                        .disabled(voice.library.history.isEmpty)
                        .confirmationDialog("Clear dictation history?", isPresented: $confirmClear) {
                            Button("Clear History", role: .destructive) { voice.library.delete() }
                        }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(width: 510, height: 480)
        #endif
        .preferredColorScheme(.dark)
        .onAppear { voice.refreshKey() }
    }

    private func open(_ item: DictationRecord, retry: Bool) {
        voice.recover(retry ? item.raw : item.result, target: session.voiceTarget, retry: retry)
        dismiss()
    }
}
