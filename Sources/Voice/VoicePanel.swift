import SwiftUI

struct VoiceRestoreButton: View {
    let voice: VoiceInput
    let compact: Bool

    var body: some View {
        Button { voice.restore() } label: {
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                if !compact { Text("语音草稿") }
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
        .accessibilityLabel("继续编辑语音草稿")
        .help("继续编辑语音草稿")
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
            if supplement { Text(down ? "松开校对" : (voice.text.isEmpty ? "按住说话" : "按住补充")).font(.subheadline) }
        }
        .foregroundStyle(down ? Color.red : WorkspaceTheme.accent)
        .frame(minWidth: 44, minHeight: 44)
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
        .accessibilityLabel(supplement ? "按住补充语音" : "按住说话")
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
    let session: TerminalSession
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
                Text("松开后校对")
            } else {
                ProgressView().controlSize(.small)
                Text("正在确认最后一句…")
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
                    Text("语音输入").font(.headline)
                    if voice.busy { recordingStatus }
                    else { Text(voice.text.isEmpty ? "按住说话，松开校对" : "已识别，可编辑").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if !voice.busy {
                    headerButton("minus", "最小化，保留草稿", action: voice.minimize)
                }
                headerButton("xmark", voice.busy ? "取消本段录音" : "关闭") {
                    if voice.busy { voice.cancelHold() }
                    else if voice.text.isEmpty { voice.discard() }
                    else { confirmDiscard = true }
                }
                .confirmationDialog("放弃语音草稿？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                    Button("放弃草稿", role: .destructive, action: voice.discard)
                    Button("取消", role: .cancel) {}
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
                    if voice.target == nil { Text("试用 · 仅复制") }
                    else if voice.target == session.voiceTarget, let target = voice.target {
                        Text("终端 / \(target.session)").lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("请回到原连接和标签后插入").foregroundStyle(.orange)
                    }
                    Spacer()
                    Text("\(voice.text.count) 字").monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.bottom, 10)
            }
            .background(WorkspaceTheme.terminal, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.09)))
            if let message = voice.message {
                Text(message).font(.caption).foregroundStyle(.orange)
            } else if voice.insertion != voice.text {
                Text("插入时换行与制表符转为空格，并移除控制字符。复制保留原文。").font(.caption)
            }
            HStack(spacing: 8) {
                #if os(iOS)
                VoiceHoldButton(voice: voice, session: session, supplement: true)
                #else
                Text(voice.text.isEmpty ? "按住 \(VoiceShortcut.current.label) 说话" : "按住 \(VoiceShortcut.current.label) 补充").font(.caption).foregroundStyle(.secondary)
                #endif
                Spacer(minLength: 0)
                Button {
                    TerminalSession.copyText(voice.text)
                    voice.message = "已复制"
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .disabled(voice.busy || voice.text.isEmpty)
                if voice.target != nil {
                    Button("插入终端") {
                        guard voice.canInsert(into: session.voiceTarget) else { return }
                        session.terminal.pasteText(voice.insertion)
                        voice.discard()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkspaceTheme.accent)
                    .foregroundStyle(.black)
                    .disabled(!voice.canInsert(into: session.voiceTarget))
                }
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: 536)
        .background(Color(white: 0.155), in: RoundedRectangle(cornerRadius: 23))
        .overlay(RoundedRectangle(cornerRadius: 23).stroke(.white.opacity(0.14)))
        .shadow(color: .black.opacity(0.32), radius: 26, y: 12)
    }

    private func headerButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 36, height: 36)
                .background(.white.opacity(0.08), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }
}
