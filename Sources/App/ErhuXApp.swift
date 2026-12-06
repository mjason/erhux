import SwiftUI
#if os(macOS)
import AppKit
import Sparkle
#endif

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
    #if os(macOS)
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    #endif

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
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updater: updaterController.updater)
            }
            ServerCommands(catalog: catalog)
            TerminalTabCommands()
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
private struct CheckForUpdatesButton: View {
    let updater: SPUUpdater
    @State private var canCheckForUpdates = false

    var body: some View {
        Button("检查更新…") {
            updater.checkForUpdates()
        }
        .disabled(!canCheckForUpdates)
        .onReceive(updater.publisher(for: \.canCheckForUpdates)) {
            canCheckForUpdates = $0
        }
    }
}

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

struct TerminalTabContext {
    let session: TerminalSession
    let snapshot: NativeStatusSnapshot
}

extension FocusedValues {
    private struct TerminalTabsKey: FocusedValueKey {
        typealias Value = TerminalTabContext
    }

    var terminalTabs: TerminalTabContext? {
        get { self[TerminalTabsKey.self] }
        set { self[TerminalTabsKey.self] = newValue }
    }
}

private struct TerminalTabCommands: Commands {
    @FocusedValue(\.terminalTabs) private var tabs

    var body: some Commands {
        let context = tabs
        CommandMenu("终端标签") {
            tabButton("上一个标签", target: .previous, context: context)
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            tabButton("下一个标签", target: .next, context: context)
                .keyboardShortcut(.tab, modifiers: .control)

            Divider()
            ForEach(1...9, id: \.self) { number in
                tabButton("切换到标签 \(number)", target: .number(number), context: context)
                    .keyboardShortcut(KeyEquivalent(Character(String(number))))
            }
        }
    }

    private func tabButton(_ title: String, target: TerminalTabShortcut, context: TerminalTabContext?) -> some View {
        Button(title) { context?.session.selectTab(using: target) }
            .disabled(context.flatMap { target.tabID(in: $0.snapshot) } == nil)
    }
}

enum TerminalTabShortcut: Equatable {
    case number(Int)
    case previous, next

    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, let key = event.charactersIgnoringModifiers, key.count == 1,
           let number = Int(key), (1...9).contains(number) {
            self = .number(number)
        } else if event.charactersIgnoringModifiers == "\t" || event.charactersIgnoringModifiers == "\u{19}" {
            switch modifiers {
            case .control: self = .next
            case [.control, .shift]: self = .previous
            default: return nil
            }
        } else {
            return nil
        }
    }

    func tabID(in snapshot: NativeStatusSnapshot) -> UInt64? {
        let tabs = snapshot.tabs
        let index: Int
        switch self {
        case .number(let number):
            guard number > 0, number <= tabs.count else { return nil }
            index = number - 1
        case .previous, .next:
            guard tabs.count > 1, let current = tabs.firstIndex(where: { $0.id == snapshot.activeTabID }) else {
                return nil
            }
            let offset = self == .next ? 1 : -1
            index = (current + offset + tabs.count) % tabs.count
        }
        return tabs[index].id
    }
}
#endif
