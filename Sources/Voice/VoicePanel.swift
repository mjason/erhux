import SwiftUI

struct VoiceRestoreButton: View {
    let voice: VoiceInput
    let compact: Bool

    var body: some View {
        Button { voice.restore() } label: {
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                if !compact { Text("Voice Draft") }
                Image(systemName: "chevron.up").font(.caption2)
            }
            .lineLimit(1)
            .foregroundStyle(WorkspaceTheme.accent)
            .padding(.horizontal, 9)
            #if os(iOS)
            .frame(minHeight: 38)
            #endif
            .background(WorkspaceTheme.accent.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Resume Editing Voice Draft")
        .help("Resume Editing Voice Draft")
    }
}

#if os(iOS)
struct VoiceRecordButton: View {
    let voice: VoiceInput
    let session: TerminalSession
    var supplement = false

    // The terminal toolbar stays visible behind the draft, but only one mic is active.
    private var phase: VoiceInput.Phase { !supplement && voice.panelVisible ? .idle : voice.phase }
    private var processing: Bool { phase == .finishing || (phase == .refining && !voice.canAppend) }
    private var recording: Bool { phase == .recording }
    private var title: String {
        if !supplement && voice.panelVisible { return String(localized: "Start Recording") }
        if recording { return String(localized: "Stop Recording") }
        if phase == .refining && !voice.canAppend { return String(localized: "Refining text…") }
        if phase == .finishing { return String(localized: "Finishing transcription…") }
        return voice.text.isEmpty ? String(localized: "Start Recording") : String(localized: "Add Voice")
    }

    var body: some View {
        Button {
            voice.toggleRecording(target: session.voiceTarget)
        } label: {
            HStack(spacing: 5) {
                if processing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: recording ? "mic.fill" : "mic")
                }
                if supplement && !processing {
                    Text(title).font(.subheadline.weight(.medium))
                }
            }
            .foregroundStyle(recording ? .white : WorkspaceTheme.accent)
            .padding(.horizontal, supplement ? 14 : 0)
            .frame(minWidth: 44, maxWidth: supplement ? nil : .infinity, minHeight: supplement ? 44 : 48)
            .background {
                if recording {
                    Capsule().fill(Color.red)
                        .frame(width: supplement ? nil : 38, height: 38)
                } else if supplement {
                    if #available(iOS 26, *) {
                        Capsule().fill(.clear).glassEffect(.regular.interactive(), in: Capsule())
                    } else {
                        Capsule().fill(.quaternary)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(processing)
        .accessibilityLabel(title)
    }
}
#endif

struct VoiceRecordingBanner: View {
    let voice: VoiceInput

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                VoiceRecordingStatus(voice: voice)
                #if os(iOS)
                Button(action: voice.cancelHold) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel This Recording")
                #endif
            }
            if !voice.text.isEmpty {
                Text(verbatim: String(voice.text.suffix(90)))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(3).truncationMode(.head)
                    #if os(iOS)
                    .padding(.bottom, 12).padding(.trailing, 12)
                    #endif
            }
        }
        #if os(iOS)
        .padding(.leading, 16).padding(.trailing, 4).padding(.vertical, 2)
        #else
        .padding(16)
        #endif
        .frame(maxWidth: 510)
        .glassPanel(in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 16)
    }
}

private struct VoiceRecordingStatus: View {
    let voice: VoiceInput

    var body: some View {
        HStack(spacing: 8) {
            if voice.phase == .recording {
                Image(systemName: "waveform").foregroundStyle(.red)
                Text(voice.started, style: .timer).monospacedDigit().frame(minWidth: 46, alignment: .leading)
                Spacer(minLength: 0)
                #if os(iOS)
                Text(voice.panelVisible ? String(localized: "Tap to stop") : String(localized: "Tap the mic again to stop"))
                    .layoutPriority(1)
                #else
                if voice.editingByVoice { Text("Tap to stop") }
                else { Text("Release to Edit") }
                #endif
            } else {
                ProgressView().controlSize(.small)
                if voice.phase == .refining { Text("Refining text…") }
                else { Text("Finishing transcription…") }
            }
        }
        .font(.subheadline)
    }
}

struct VoiceLayer: View {
    let voice: VoiceInput
    let session: TerminalSession?
    @State private var confirmDiscard = false

    var body: some View {
        ZStack {
            if voice.panelVisible {
                Color.black.opacity(0.45).ignoresSafeArea().onTapGesture {}
                #if os(iOS)
                GeometryReader { bounds in
                    panel(width: 648, editorHeight: 148, compact: bounds.size.height < 400)
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                #else
                panel(width: 536, editorHeight: 180).padding(12)
                #endif
            }
            #if os(macOS)
            if voice.busy && !voice.panelVisible {
                VoiceRecordingBanner(voice: voice)
                    .padding(.bottom, 115)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
            }
            #endif
        }
    }

    private var emptyHint: String {
        #if os(iOS)
        String(localized: "Tap the mic to start recording")
        #else
        String(localized: "Hold to talk, release to edit")
        #endif
    }

    private func panel(width: CGFloat, editorHeight: CGFloat, compact: Bool = false) -> some View {
        VStack(spacing: compact ? 6 : 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.title3)
                    .foregroundStyle(WorkspaceTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(WorkspaceTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 2) {
                    if voice.editingByVoice { Text("Voice Edit").font(.headline) }
                    else { Text("Voice Input").font(.headline) }
                    if voice.busy { VoiceRecordingStatus(voice: voice) }
                    else if voice.refined { Text("DeepSeek · Processed").font(.caption).foregroundStyle(.secondary) }
                    else { Text(voice.text.isEmpty ? emptyHint : String(localized: "Ready to edit")).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if voice.phase == .refining {
                    Button("Use Original", action: voice.useOriginal).workspaceButtonStyle()
                } else {
                    if !voice.busy && (voice.canEditByVoice || !voice.library.snippets.isEmpty || session != nil) {
                        draftTools
                    }
                    if voice.original != nil && !voice.busy {
                        headerButton("arrow.uturn.backward", String(localized: "Use Original"), action: voice.useOriginal)
                    }
                    if !voice.busy {
                        headerButton("minus", String(localized: "Minimize and Keep Draft"), action: voice.minimize)
                    }
                    headerButton("xmark", voice.busy ? String(localized: "Cancel This Recording") : String(localized: "Close")) {
                        if voice.busy { voice.cancelHold() }
                        else if voice.text.isEmpty { voice.discard() }
                        else { confirmDiscard = true }
                    }
                    .confirmationDialog("Discard this voice draft?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button("Discard Draft", role: .destructive, action: voice.discard)
                        Button("Cancel", role: .cancel) {}
                    }
                }
            }
            VStack(spacing: 0) {
                Group {
                    if voice.busy {
                        Text(verbatim: String(voice.liveText.suffix(230)))
                            .truncationMode(.head).padding(12)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        VoiceEditor(voice: voice).id(voice.editorRevision)
                    }
                }
                .frame(minHeight: 52, idealHeight: 148, maxHeight: editorHeight)
                HStack {
                    if voice.target == nil { Text("Tryout · Copy Only") }
                    else if voice.target == session?.voiceTarget, let target = voice.target {
                        Text("Terminal / \(target.session)").lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Return to the original session and tab to insert.").foregroundStyle(.orange)
                    }
                    Spacer()
                    Text("Characters: \(voice.text.count)").monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.bottom, 10)
            }
            .background(WorkspaceTheme.terminal, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.09)))
            if let message = voice.message {
                HStack {
                    Text(message).font(.caption).foregroundStyle(.orange)
                    #if os(iOS)
                    Spacer(minLength: 0)
                    #endif
                    if voice.retryText != nil && voice.canRetry && !voice.busy {
                        Button("Retry Cleanup", action: voice.retryCleanup)
                            .workspaceButtonStyle()
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                #if os(iOS)
                .frame(minHeight: 36) // Keep the editor in place when typing removes Retry Cleanup.
                #endif
            } else if voice.insertion != voice.text {
                Text("Insert replaces line breaks and tabs with spaces and removes control characters. Copy keeps the original text.").font(.caption)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    recordingControl
                    Spacer(minLength: 0)
                    copyButton
                    insertButtons
                }
                VStack(spacing: 8) {
                    HStack {
                        recordingControl
                        Spacer(minLength: 0)
                        #if os(macOS)
                        copyButton
                        #endif
                    }
                    HStack(spacing: 8) {
                        #if os(iOS)
                        copyButton
                        #endif
                        Spacer(minLength: 0)
                        insertButtons
                    }
                }
            }
            .buttonBorderShape(.capsule)
            #if os(macOS)
            .controlSize(.large)
            #else
            .controlSize(.regular)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, compact ? 10 : 16)
        .frame(maxWidth: width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
        .onAppear { voice.refreshKey() }
        .shadow(color: .black.opacity(0.32), radius: 26, y: 12)
    }

    @ViewBuilder private var recordingControl: some View {
        if voice.editingByVoice && voice.phase != .refining {
            Button("Stop Recording", systemImage: "stop.fill", action: voice.release)
                .foregroundStyle(.red).workspaceButtonStyle()
                .disabled(voice.phase != .recording)
        } else if !voice.busy || voice.canAppend || voice.phase == .recording {
            if voice.canEditByVoice && !voice.busy {
                Button(action: voice.toggleVoiceEdit) {
                    Label("Voice Edit", systemImage: "pencil.and.outline")
                        .frame(minHeight: actionLabelHeight)
                }
                .workspaceButtonStyle()
                .help("Speak to edit selected text, or the whole draft if nothing is selected.")
            }
            #if os(iOS)
            if let session { VoiceRecordButton(voice: voice, session: session, supplement: true) }
            #else
            Text(voice.text.isEmpty ? String(localized: "Hold \(VoiceShortcut.current.label) to talk") : String(localized: "Hold \(VoiceShortcut.current.label) to add more"))
                .font(.caption).foregroundStyle(.secondary)
            #endif
        }
    }

    private var actionLabelHeight: CGFloat? {
        #if os(iOS)
        30 // With the regular button insets, match the 44 pt microphone.
        #else
        nil
        #endif
    }

    private var copyButton: some View {
        Button {
            voice.copyDraft()
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
                .frame(minHeight: actionLabelHeight)
        }
        .workspaceButtonStyle()
        .disabled(voice.busy || voice.text.isEmpty)
    }

    @ViewBuilder private var insertButtons: some View {
        if let session, voice.target != nil {
            Group {
                Button {
                    insert(into: session, submit: false)
                } label: {
                    Text("Insert").frame(minHeight: actionLabelHeight)
                }
                .workspaceButtonStyle()
                .help("Insert in Terminal")
                Button {
                    insert(into: session, submit: true)
                } label: {
                    Label("Insert & Return", systemImage: "return")
                        .frame(minHeight: actionLabelHeight)
                }
                .workspaceButtonStyle(prominent: true)
            }
            .disabled(!voice.canInsert(into: session.voiceTarget))
        }
    }

    private func insert(into session: TerminalSession, submit: Bool) {
        guard let mode = session.terminal.terminalInputStateSnapshot() else { return }
        voice.insert(into: session.voiceTarget, bracketed: mode.bracketedPasteMode,
                     submit: submit, send: session.terminal.send(data:))
    }

    private var draftTools: some View {
        Menu {
            if let session {
                Button("Add to Follow-up Queue", systemImage: "text.badge.plus") {
                    guard voice.canInsert(into: session.voiceTarget), let target = session.voiceTarget else { return }
                    session.followUps.append(voice.text, to: target)
                    voice.confirmEdits()
                    voice.discard()
                }.disabled(!voice.canInsert(into: session.voiceTarget))
            }
            if voice.canEditByVoice {
                Section(voice.selection.length > 0 ? String(localized: "Send Selection to DeepSeek") : String(localized: "Send Entire Draft to DeepSeek")) {
                    ForEach(VoiceTransform.allCases, id: \.self) { action in
                        Button { voice.apply(action) } label: { Label(action.title, systemImage: action.icon) }
                    }
                }
            }
            if !voice.library.snippets.isEmpty {
                Section("Voice Snippets") {
                    ForEach(voice.library.snippets) { snippet in
                        Button { voice.insertSnippet(snippet) } label: { Text(verbatim: snippet.trigger) }
                    }
                }
            }
        } label: {
            Label("Draft Tools", systemImage: "wand.and.stars")
                .labelStyle(.iconOnly)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18, height: 18)
        }
        #if os(macOS)
        .menuStyle(.button)
        #endif
        .menuIndicator(.hidden)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .workspaceButtonStyle()
        .help("Draft Tools")
    }

    private func headerButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18, height: 18)
        }
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .workspaceButtonStyle()
        .help(title)
    }
}
