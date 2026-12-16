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
                        .buttonStyle(WorkspaceRowStyle())
                        Button("Edit \(server.displayName)", systemImage: "pencil") {
                            self.editor = server
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.circle)
                        .workspaceButtonStyle()
                        .help("Edit \(server.displayName)")
                        #if os(iOS)
                        .controlSize(.large)
                        #endif
                    }
                    .padding(.vertical, 5)
                }
                .navigationTitle("Servers")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Add Server", systemImage: "plus") {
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
            Section("Servers") {
                TextField("Name (optional)", text: $server.name)
                TextField("Hostname or IP Address", text: $server.profile.host)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                TextField("UDP Port", text: $port)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
            #if os(macOS)
            Section("Terminal") {
                Toggle("Switch Input Source for SPC", isOn: Binding(
                    get: { server.profile.usesSPCInputMethod },
                    set: { server.profile.spcInputMethod = $0 }
                ))
            }
            #endif
            Section("Authentication") {
                SecureField("64-digit hexadecimal access token", text: $token)
                Button(server.profile.certificateChain.isEmpty ? String(localized: "Import CA Certificate") : String(localized: "Replace CA Certificate"),
                       systemImage: server.profile.certificateChain.isEmpty ? "doc.badge.plus" : "checkmark.shield") {
                    shouldImportCA = true
                }
                #if os(macOS)
                .workspaceButtonStyle()
                .buttonBorderShape(.capsule)
                #endif
                if !server.profile.certificateChain.isEmpty {
                    Button("Use System Trust", role: .destructive) { server.profile.certificateChain = [] }
                        #if os(macOS)
                        .workspaceButtonStyle()
                        #endif
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("Connection Settings")
        #if os(macOS)
        .workspaceActions {
            Spacer()
            Button("Back", action: cancel)
                .workspaceButtonStyle()
                .keyboardShortcut(.cancelAction)
            Button("Save and Connect", action: saveProfile)
                .workspaceButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
        }
        #else
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Back", action: cancel) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save and Connect", action: saveProfile).workspaceButtonStyle(prominent: true)
            }
        }
        #endif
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
