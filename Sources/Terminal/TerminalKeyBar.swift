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
            if session.spcMenu != nil {
                HStack(spacing: 0) {
                    key("Esc", description: "Escape", action: session.closeSPC)
                    key(String(localized: "Back"), icon: "chevron.backward") { session.handleSPCKey("\u{7f}") }
                    key(String(localized: "Up Arrow"), icon: "arrow.up") { session.handleSPCKey("\u{1b}[A") }
                    key(String(localized: "Down Arrow"), icon: "arrow.down") { session.handleSPCKey("\u{1b}[B") }
                    key(String(localized: "Return"), icon: "return") { session.handleSPCKey("\r") }
                }
            } else if session.monitor != nil {
                HStack(spacing: 0) {
                    key(String(localized: "Show or Hide Keyboard"), icon: "keyboard") {
                        if session.terminal.isFirstResponder { _ = session.terminal.resignFirstResponder() }
                        else { _ = session.terminal.becomeFirstResponder() }
                    }
                    key("SPC", description: String(localized: "SPC menu, Control D")) { session.openSPC() }
                    key("Esc", description: "Escape", action: session.closeMonitor)
                }
            } else if session.selectingText && !voice.busy {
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
        .buttonStyle(WorkspaceRowStyle(radius: 20))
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
                    throw ErhuError.server(String(localized: "Couldn’t read the selected image."))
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
            key(String(localized: "Cancel"), action: session.endSelection)
            Text("Double-tap a word and drag to adjust").font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
            key(String(localized: "Select All")) { session.terminal.selectAll(nil) }
            key(String(localized: "Copy"), action: session.copyOrSelect)
        }
    }

    @ViewBuilder private var clipboard: some View {
        key(String(localized: "Show or Hide Keyboard"), icon: "keyboard") {
            if session.terminal.isFirstResponder { _ = session.terminal.resignFirstResponder() }
            else { _ = session.terminal.becomeFirstResponder() }
        }
        key(String(localized: "Select and Copy"), icon: "doc.on.doc", action: session.copyOrSelect)
        if session.isUploadingAttachment {
            Button(action: session.cancelAttachmentPaste) {
                ProgressView().controlSize(.small).keySlot()
            }
            .accessibilityLabel("Uploading. Tap to cancel.")
        } else {
            Menu {
                Button("Choose from Photos", systemImage: "photo") { showingPhotos = true }
                Button("Choose File", systemImage: "folder") { showingFiles = true }
            } label: {
                Image(systemName: "doc.on.clipboard").keySlot()
            } primaryAction: {
                session.terminal.paste(nil)
            }
            .menuStyle(.button)
            .buttonStyle(WorkspaceRowStyle(radius: 20))
            .accessibilityLabel("Paste")
            .accessibilityHint("Touch and hold to choose an attachment from Photos or Files.")
        }
        VoiceRecordButton(voice: voice, session: session)
    }

    @ViewBuilder private var commands: some View {
        key("SPC", description: String(localized: "SPC menu, Control D")) { session.openSPC() }
        key("Esc", description: "Escape") { session.sendKey([27]) }
        key("Tab") { session.sendKey([9]) }
        key("^C", description: "Control C") { session.sendKey([3]) }
    }

    @ViewBuilder private var arrows: some View {
        key(String(localized: "Left Arrow"), icon: "arrow.left", action: session.terminal.sendKeyLeft)
        key(String(localized: "Up Arrow"), icon: "arrow.up", action: session.terminal.sendKeyUp)
        key(String(localized: "Down Arrow"), icon: "arrow.down", action: session.terminal.sendKeyDown)
        key(String(localized: "Right Arrow"), icon: "arrow.right", action: session.terminal.sendKeyRight)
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
