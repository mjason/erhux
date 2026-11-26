import SwiftUI
import UniformTypeIdentifiers

struct ServerPicker: View {
    @Environment(ServerCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var editor: SavedServer?

    let selectedID: SavedServer.ID?
    let openServer: (SavedServer, Bool) -> Void

    init(selectedID: SavedServer.ID?, edit: SavedServer? = nil, openServer: @escaping (SavedServer, Bool) -> Void) {
        self.selectedID = selectedID
        self.openServer = openServer
        _editor = State(initialValue: edit)
    }

    var body: some View {
        NavigationStack {
            if let editor {
                ConnectionSettings(server: editor, cancel: { self.editor = nil }) { openServer($0, true) }
                    .id(editor.id)
            } else {
                List(catalog.servers) { server in
                    HStack(spacing: 12) {
                        Button {
                            openServer(server, false)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "server.rack")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(server.displayName)
                                    Text(server.profile.endpoint)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedID == server.id {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button("编辑 \(server.displayName)", systemImage: "pencil") {
                            self.editor = server
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 5)
                }
                .navigationTitle("服务器")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button("添加服务器", systemImage: "plus") {
                            editor = SavedServer(profile: ServerProfile(host: ""))
                        }
                    }
                }
            }
        }
    }
}

private struct ConnectionSettings: View {
    @Environment(ServerCatalog.self) private var catalog
    @State private var server: SavedServer
    @State private var port: String
    @State private var token = ""
    @State private var shouldImportCA = false
    @State private var error: String?

    let cancel: () -> Void
    let save: (SavedServer) -> Void

    init(server: SavedServer, cancel: @escaping () -> Void, save: @escaping (SavedServer) -> Void) {
        _server = State(initialValue: server)
        _port = State(initialValue: String(server.profile.port))
        self.cancel = cancel
        self.save = save
    }

    var body: some View {
        Form {
            Section("服务器") {
                TextField("名称（可选）", text: $server.name)
                TextField("主机名或 IP", text: $server.profile.host)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                TextField("UDP 端口", text: $port)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
            #if os(macOS)
            Section("终端") {
                Toggle("SPC 自动切换输入法", isOn: Binding(
                    get: { server.profile.usesSPCInputMethod },
                    set: { server.profile.spcInputMethod = $0 }
                ))
            }
            #endif
            Section("认证") {
                SecureField("64 位十六进制访问令牌", text: $token)
                Button(server.profile.certificateChain.isEmpty ? "导入 CA 证书" : "替换 CA 证书",
                       systemImage: server.profile.certificateChain.isEmpty ? "doc.badge.plus" : "checkmark.shield") {
                    shouldImportCA = true
                }
                if !server.profile.certificateChain.isEmpty {
                    Button("使用系统信任", role: .destructive) { server.profile.certificateChain = [] }
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("连接设置")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("返回", action: cancel) }
            ToolbarItem(placement: .confirmationAction) { Button("保存并连接", action: saveProfile) }
        }
        .fileImporter(isPresented: $shouldImportCA, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                server.profile.certificateChain = try ServerProfile.readCertificates(Data(contentsOf: url))
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func saveProfile() {
        do {
            let host = server.profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || "/[]".contains($0) }),
                  let number = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)), number > 0 else {
                throw ErhuError.invalidProfile
            }
            server.profile.host = host
            server.profile.port = number
            server.name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
            try catalog.save(server, tokenText: token)
            token = ""
            save(server)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
