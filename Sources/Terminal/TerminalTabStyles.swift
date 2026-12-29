import SwiftUI

@MainActor @Observable
final class TerminalTabStyles {
    enum Icon: String, CaseIterable, Codable {
        case automatic = "terminal"
        case code = "chevron.left.forwardslash.chevron.right"
        case chart = "chart.xyaxis.line"
        case
            server = "server.rack"
        case bot = "sparkles"
        case tests = "checkmark.diamond"
        case web = "globe"
        var title: LocalizedStringKey {
            switch self {
            case .automatic: "Automatic"
            case .code: "Code"
            case .chart: "Chart"
            case .server: "Server"
            case .bot: "Agent"
            case .tests: "Tests"
            case .web: "Web"
            }
        }
    }
    enum Tint: String, CaseIterable, Codable {
        case automatic, blue, green, amber, purple, coral
        var title: LocalizedStringKey {
            switch self {
            case .automatic: "Default Color"
            case .blue: "Blue"
            case .green: "Green"
            case .amber: "Orange"
            case .purple: "Purple"
            case .coral: "Red"
            }
        }
        var color: Color {
            switch self {
            case .automatic: WorkspaceTheme.secondary
            case .blue: .cyan
            case .green: .mint
            case .amber: .orange
            case .purple: .purple
            case .coral: .red
            }
        }
    }
    struct Style: Codable {
        var symbol = Icon.automatic
        var color = Tint.automatic
        var pinned = false
        var icon: String? { symbol == .automatic ? nil : symbol.rawValue }
        var tint: Color { color.color }
    }

    private var scope = ""
    private var items = [String: Style]()
    func use(endpoint: String) {
        scope = "erhu.appearance.1." + endpoint
        items =
            UserDefaults.standard.data(forKey: scope).flatMap {
                try? JSONDecoder().decode([String: Style].self, from: $0)
            } ?? [:]
    }
    private func key(_ view: NativeStatusSnapshot, _ tab: UInt64) -> String {
        "\(view.session)/\(view.version.epoch)/\(tab)"
    }
    func style(_ view: NativeStatusSnapshot, _ tab: UInt64) -> Style {
        items[key(view, tab)] ?? Style()
    }
    func edit(_ view: NativeStatusSnapshot, _ tab: UInt64, _ mutate: (inout Style) -> Void) {
        guard view.tabs.contains(where: { $0.id == tab }) else { return }
        mutate(&items[key(view, tab), default: Style()])
        if !scope.isEmpty { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: scope) }
    }
    func ordered(_ view: NativeStatusSnapshot) -> NativeStatusSnapshot {
        guard !items.isEmpty else { return view }
        var copy = view
        copy.tabs = view.tabs.filter { style(view, $0.id).pinned } + view.tabs.filter { !style(view, $0.id).pinned }
        return copy
    }
}
