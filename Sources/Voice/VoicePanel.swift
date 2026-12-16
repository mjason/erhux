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
struct VoiceHoldButton: View {
    let voice: VoiceInput
    let session: TerminalSession
    var supplement = false
    @GestureState private var down = false
    @State private var tracking = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: down ? "mic.fill" : "mic")
            if supplement { Text(down ? String(localized: "Release to Review") : (voice.text.isEmpty ? String(localized: "Hold to Talk") : String(localized: "Hold to Add"))).font(.subheadline) }
        }
        .foregroundStyle(down ? Color.red : WorkspaceTheme.accent)
        .padding(.horizontal, supplement ? 14 : 0)
        .frame(minWidth: 44, maxWidth: supplement ? nil : .infinity, minHeight: supplement ? 44 : 48)
        .background {
            if supplement {
                if #available(iOS 26, *) {
                    Capsule().fill(.clear).glassEffect(.regular.interactive(), in: Capsule())
                } else {
                    Capsule().fill(.quaternary)
                }
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($down) { _, current, _ in current = true }
            .onChanged { _ in
                guard !tracking else { return }
                tracking = true
                voice.press(target: session.voiceTarget)
            }
            .onEnded { _ in end() })
        .onChange(of: down) { _, pressed in if !pressed { end() } }
        .onDisappear { end() }
        .accessibilityLabel(supplement ? String(localized: "Hold to Add More") : String(localized: "Hold to Talk"))
    }

    private func end() {
        guard tracking else { return }
        tracking = false
        voice.release()
    }
}
#endif

struct VoiceLayer: View {
    let voice: VoiceInput
    let session: TerminalSession?
    @State private var confirmDiscard = false

    var body: some View {
        ZStack {
            if voice.panelVisible {
                Color.black.opacity(0.45).ignoresSafeArea().onTapGesture {}
                panel.padding(12)
            } else if voice.busy {
                VStack(spacing: 8) {
                    recordingStatus
                    if !voice.text.isEmpty {
                        Text(verbatim: String(voice.text.suffix(90)))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(3).truncationMode(.head)
                    }
                }
                .padding(16)
                .frame(maxWidth: 510)
                .glassPanel(in: RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal, 16)
                .padding(.bottom, 115)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            }
        }
    }

    private var recordingStatus: some View {
        HStack(spacing: 8) {
            if voice.phase == .recording {
                Image(systemName: "waveform").foregroundStyle(.red)
                Text(voice.started, style: .timer).monospacedDigit()
                Spacer()
                Text("Release to Edit")
            } else {
                ProgressView().controlSize(.small)
                Text("Finishing transcription…")
            }
        }
        .font(.subheadline)
    }

    private var panel: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.title3)
                    .foregroundStyle(WorkspaceTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(WorkspaceTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Voice Input").font(.headline)
                    if voice.busy { recordingStatus }
                    else { Text(voice.text.isEmpty ? String(localized: "Hold to talk, release to edit") : String(localized: "Ready to edit")).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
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
            VStack(spacing: 0) {
                Group {
                    if voice.busy {
                        Text(verbatim: String(voice.text.suffix(230)))
                            .truncationMode(.head).padding(12)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        VoiceEditor(voice: voice)
                    }
                }
                .frame(minHeight: 52, idealHeight: 148, maxHeight: 180)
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
                Text(message).font(.caption).foregroundStyle(.orange)
            } else if voice.insertion != voice.text {
                Text("Insert replaces line breaks and tabs with spaces and removes control characters. Copy keeps the original text.").font(.caption)
            }
            HStack(spacing: 8) {
                #if os(iOS)
                if let session { VoiceHoldButton(voice: voice, session: session, supplement: true) }
                #else
                Text(voice.text.isEmpty ? String(localized: "Hold \(VoiceShortcut.current.label) to talk") : String(localized: "Hold \(VoiceShortcut.current.label) to add more")).font(.caption).foregroundStyle(.secondary)
                #endif
                Spacer(minLength: 0)
                Button {
                    TerminalSession.copyText(voice.text)
                    voice.message = String(localized: "Copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .workspaceButtonStyle()
                .disabled(voice.busy || voice.text.isEmpty)
                if let session, voice.target != nil {
                    Button("Insert in Terminal") {
                        guard voice.canInsert(into: session.voiceTarget) else { return }
                        session.terminal.pasteText(voice.insertion)
                        voice.discard()
                    }
                    .workspaceButtonStyle(prominent: true)
                    .disabled(!voice.canInsert(into: session.voiceTarget))
                }
            }
            .buttonBorderShape(.capsule)
            #if os(macOS)
            .controlSize(.large)
            #else
            .controlSize(.regular)
            #endif
        }
        .padding(16)
        .frame(maxWidth: 536)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
        .shadow(color: .black.opacity(0.32), radius: 26, y: 12)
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
