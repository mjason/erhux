import SwiftUI

struct TerminalDestination: Codable, Hashable {
    enum LaunchAction: Codable, Hashable { case chooseServer, addServer }


    var windowID = UUID()
    var serverID: UUID?
    var session = "main"
    var launchAction: LaunchAction?
}

@main
struct ErhuXApp: App {
    @State private var catalog = ServerCatalog()

    var body: some Scene {
        #if os(macOS)
        WindowGroup("ErhuX", id: "terminal", for: TerminalDestination.self) { $destination in
            WorkspaceView(destination: $destination)
                .environment(catalog)
                .frame(minWidth: 460, minHeight: 310)
        }
        .defaultSize(width: 900, height: 580)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            ServerCommands(catalog: catalog)
        }
        #else
        WindowGroup("ErhuX") {
            WorkspaceView()
                .environment(catalog)
        }
        #endif
    }
}

#if os(macOS)
private struct ServerCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let catalog: ServerCatalog

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新建终端窗口", systemImage: "macwindow.badge.plus") {
                openWindow(id: "terminal", value: TerminalDestination(launchAction: .chooseServer))
            }
            .keyboardShortcut("n")

            Menu("连接服务器", systemImage: "server.rack") {
                ForEach(catalog.servers) { server in
                    Button(server.displayName, systemImage: "server.rack") {
                        openWindow(id: "terminal", value: TerminalDestination(serverID: server.id))
                    }
                }
                Divider()
                Button("添加服务器", systemImage: "plus") {
                    openWindow(id: "terminal", value: TerminalDestination(launchAction: .addServer))
                }
            }
        }
    }
}
#endif
