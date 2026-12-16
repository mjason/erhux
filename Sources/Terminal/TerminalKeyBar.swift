#if os(iOS)
import PhotosUI
import SwiftUI

struct TerminalKeyBar: View {
    let session: TerminalSession
    let voice: VoiceInput
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 17
    @State private var showingPhotos = false
    @State private var showingFiles = false
    @State private var photo: PhotosPickerItem?

    var body: some View {
        Group {
            if session.selectingText {
                selectionBar
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        clipboard
                        commands
                        arrows
                    }
                    VStack(spacing: 1) {
                        HStack(spacing: 0) {
                            clipboard
                            commands
                        }
                        HStack(spacing: 0) { arrows }
                    }
                    VStack(spacing: 1) {
                        HStack(spacing: 0) { clipboard }
                        HStack(spacing: 0) { commands }
                        HStack(spacing: 0) { arrows }
                    }
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            clipboard
                            commands
                            arrows
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
        .padding(4)
        .glassPanel(in: RoundedRectangle(cornerRadius: 24))
        .frame(maxWidth: 720)
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain)
        .photosPicker(isPresented: $showingPhotos, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            session.pasteAttachments {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else {
                    throw ErhuError.server("无法读取所选图片。")
                }
                return [try await ClipboardUpload.image(image)]
            }
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): session.pasteAttachments { [.file(url)] }
            case .failure(let error): session.attachmentPasteError = error.localizedDescription
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 0) {
            key("取消", action: session.endSelection)
            Text("双击选词，拖动调整").font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
            key("全选") { session.terminal.selectAll(nil) }
            key("复制", action: session.copyOrSelect)
        }
    }

    @ViewBuilder private var clipboard: some View {
        key("显示或隐藏键盘", icon: "keyboard") {
            if session.terminal.isFirstResponder { _ = session.terminal.resignFirstResponder() }
            else { _ = session.terminal.becomeFirstResponder() }
        }
        key("选择并复制", icon: "doc.on.doc", action: session.copyOrSelect)
        if session.isUploadingAttachment {
            Button(action: session.cancelAttachmentPaste) {
                ProgressView().controlSize(.small).keySlot()
            }
            .accessibilityLabel("正在上传，点按取消")
        } else {
            Menu {
                Button("从相册选取", systemImage: "photo") { showingPhotos = true }
                Button("选取文件", systemImage: "folder") { showingFiles = true }
            } label: {
                Image(systemName: "doc.on.clipboard").keySlot()
            } primaryAction: {
                session.terminal.paste(nil)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("粘贴")
            .accessibilityHint("长按可从相册或文件选取附件")
        }
        VoiceHoldButton(voice: voice, session: session)
    }

    @ViewBuilder private var commands: some View {
        key("SPC", description: "SPC 菜单，Control D") { session.openSPC() }
        key("Esc", description: "Escape") { session.sendKey([27]) }
        key("Tab") { session.sendKey([9]) }
        key("^C", description: "Control C") { session.sendKey([3]) }
    }

    @ViewBuilder private var arrows: some View {
        key("左方向键", icon: "arrow.left", action: session.terminal.sendKeyLeft)
        key("上方向键", icon: "arrow.up", action: session.terminal.sendKeyUp)
        key("下方向键", icon: "arrow.down", action: session.terminal.sendKeyDown)
        key("右方向键", icon: "arrow.right", action: session.terminal.sendKeyRight)
    }

    private func key(_ label: String, icon: String? = nil, description: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let icon { Image(systemName: icon) } else { Text(label) }
            }
            .keySlot()
        }
        .accessibilityLabel(description ?? label)
    }
}

private extension View {
    func keySlot() -> some View {
        fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
    }
}
#endif
