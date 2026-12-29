import SwiftUI
import UserNotifications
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
    init() {
        UNUserNotificationCenter.current().delegate = TaskNotifications.shared
    }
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
            WorkbenchCommands()
        }

        Settings {
            MacVoiceSettings()
                .preferredColorScheme(.dark)
        }
        .windowResizability(.contentSize)
        #else
        WindowGroup("ErhuX") {
            WorkspaceView()
                .environment(catalog)
        }
        .commands { TerminalTabCommands(); WorkbenchCommands() }
        #endif
        WindowGroup("Code Review", id: WorkspaceWindow.scene, for: UUID.self) { $window in
            #if os(macOS)
            WorkspaceWindowView(id: window).frame(minWidth: 340, minHeight: 270)
            #else
            NavigationStack { WorkspaceWindowView(id: window).navigationBarTitleDisplayMode(.inline) }
            #endif
        }
        #if os(macOS)
        .defaultSize(width: 800, height: 620).windowToolbarStyle(.unifiedCompact)
        #endif
    }
}

#if os(macOS)
private struct CheckForUpdatesButton: View {
    let updater: SPUUpdater
    @State private var canCheckForUpdates = false

    var body: some View {
        Button("Check for Updates…") {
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
            Button("New Terminal Window", systemImage: "macwindow.badge.plus") {
                openWindow(id: "terminal", value: TerminalDestination(launchAction: .chooseServer))
            }
            .keyboardShortcut("n")

            Menu("Connect to Server", systemImage: "server.rack") {
                ForEach(catalog.servers) { server in
                    Button(server.displayName, systemImage: "server.rack") {
                        openWindow(id: "terminal", value: TerminalDestination(serverID: server.id))
                    }
                }
                Divider()
                Button("Add Server", systemImage: "plus") {
                    openWindow(id: "terminal", value: TerminalDestination(launchAction: .addServer))
                }
            }
        }
    }
}

#endif

struct TerminalTabContext {
    let session: TerminalSession
    let snapshot: NativeStatusSnapshot
}

struct ReviewTabContext {
    let tabs: [ReviewTab]
    let current: ReviewTab?
    let select: (ReviewTab) -> Void

    func tab(for shortcut: TerminalTabShortcut) -> ReviewTab? {
        let index = current.flatMap { tabs.firstIndex(of: $0) }
        return shortcut.index(count: tabs.count, current: index).map { tabs[$0] }
    }
}

extension FocusedValues {
    private struct ReviewTabsKey: FocusedValueKey {
        typealias Value = ReviewTabContext
    }

    var reviewTabs: ReviewTabContext? {
        get { self[ReviewTabsKey.self] }
        set { self[ReviewTabsKey.self] = newValue }
    }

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
    @FocusedValue(\.reviewTabs) private var files

    var body: some Commands {
        let context = tabs
        let review = files
        CommandMenu(review == nil ? String(localized: "Terminal Tabs") : String(localized: "File Tabs")) {
            tabButton("Previous Tab", target: .previous, context: context, files: review)
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            tabButton("Next Tab", target: .next, context: context, files: review)
                .keyboardShortcut(.tab, modifiers: .control)

            Divider()
            ForEach(1...9, id: \.self) { number in
                tabButton("Switch to Tab \(number)", target: .number(number), context: context, files: review)
                    .keyboardShortcut(KeyEquivalent(Character(String(number))))
            }
        }
    }

    private func tabButton(
        _ title: LocalizedStringKey, target: TerminalTabShortcut, context: TerminalTabContext?, files: ReviewTabContext?
    ) -> some View {
        let file = files?.tab(for: target)
        return Button(title) {
            if let file { files?.select(file) } else { context?.session.selectTab(using: target) }
        }
        .disabled(file == nil && context.flatMap { target.tabID(in: $0.snapshot) } == nil)
    }
}

enum TerminalTabShortcut: Equatable {
    case number(Int)
    case previous, next

    #if os(macOS)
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

    #endif

    func tabID(in snapshot: NativeStatusSnapshot) -> UInt64? {
        let tabs = snapshot.tabs
        let current = tabs.firstIndex { $0.id == snapshot.activeTabID }
        return index(count: tabs.count, current: current).map { tabs[$0].id }
    }

    func index(count: Int, current: Int?) -> Int? {
        switch self {
        case .number(let number):
            guard number > 0, number <= count else { return nil }
            return number - 1
        case .previous, .next:
            guard count > 1, let current else { return nil }
            let offset = self == .next ? 1 : -1
            return (current + offset + count) % count
        }
    }
}
