import Foundation

/// Paths are advertised in server order. Labels and SF Symbols stay local.
struct NativeSPC: Equatable, Sendable {
    struct Item: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let icon: String
        var key: String { String(id.suffix(1)) }
        var parent: String { String(id.dropLast()) }
        var destructive: Bool { id == "c" || id == "wx" }

        init?(_ path: String) {
            id = path
            switch path {
            case "s": (title, icon) = (String(localized: "Split Below"), "rectangle.split.1x2")
            case "v": (title, icon) = (String(localized: "Split Right"), "rectangle.split.2x1")
            case "p": (title, icon) = (String(localized: "Switch Pane…"), "square.grid.2x2")
            case "t": (title, icon) = (String(localized: "Switch Tab…"), "rectangle.on.rectangle")
            case "n": (title, icon) = (String(localized: "New Tab"), "plus.square")
            case "c": (title, icon) = (String(localized: "Close Tab"), "xmark.square")
            case "w": (title, icon) = (String(localized: "Pane Tools"), "rectangle.3.group")
            case "e": (title, icon) = (String(localized: "Session"), "server.rack")
            case "/": (title, icon) = (String(localized: "Search Scrollback"), "magnifyingglass")
            case "m": (title, icon) = (String(localized: "Resource Monitor"), "waveform.path.ecg")
            case "wm": (title, icon) = (String(localized: "Move Focus"), "arrow.up.and.down.and.arrow.left.and.right")
            case "wr": (title, icon) = (String(localized: "Resize Pane"), "arrow.left.and.right")
            case "wf": (title, icon) = (String(localized: "Toggle Full Screen"), "arrow.up.left.and.arrow.down.right")
            case "wa": (title, icon) = (String(localized: "Toggle Floating Panes"), "macwindow.on.rectangle")
            case "wx": (title, icon) = (String(localized: "Close Focused Pane"), "xmark.rectangle")
            case "wmh": (title, icon) = (String(localized: "Focus Left"), "arrow.left")
            case "wmj": (title, icon) = (String(localized: "Focus Below"), "arrow.down")
            case "wmk": (title, icon) = (String(localized: "Focus Above"), "arrow.up")
            case "wml": (title, icon) = (String(localized: "Focus Right"), "arrow.right")
            case "wrg": (title, icon) = (String(localized: "Grow Pane"), "plus.magnifyingglass")
            case "wrs": (title, icon) = (String(localized: "Shrink Pane"), "minus.magnifyingglass")
            case "en": (title, icon) = (String(localized: "New Session"), "plus.rectangle.on.folder")
            case "es": (title, icon) = (String(localized: "Switch Session…"), "arrow.left.arrow.right")
            case "em": (title, icon) = (String(localized: "Manage Sessions…"), "slider.horizontal.3")
            case "ed": (title, icon) = (String(localized: "Detach"), "rectangle.portrait.and.arrow.right")
            case "et": (title, icon) = (String(localized: "Take Over Session"), "person.crop.circle.badge.checkmark")
            default: return nil
            }
        }
    }

    let epoch: UInt64
    let tab: UInt64
    let pane: UInt32
    let items: [Item]

    init?(epoch: UInt64, tab: UInt64?, pane: UInt32?, paths: [String]?) {
        guard let tab, let pane, let paths, !paths.isEmpty, paths.count <= 64 else { return nil }
        let items = paths.compactMap(Item.init)
        let ids = Set(paths)
        guard ids.count == paths.count, items.count == paths.count,
              items.allSatisfy({ $0.parent.isEmpty || ids.contains($0.parent) }),
              ["w", "wm", "wr", "e"].allSatisfy({ group in
                  !ids.contains(group) || items.contains { $0.parent == group }
              }) else { return nil }
        self.epoch = epoch
        self.tab = tab
        self.pane = pane
        self.items = items
    }

    func hasChildren(_ path: String) -> Bool { items.contains { $0.parent == path } }

    struct Menu: Equatable {
        let definition: NativeSPC
        private(set) var page = ""
        private(set) var selection = 0
        var rows: [Item] { definition.items.filter { $0.parent == page } }
        var title: String { definition.items.first { $0.id == page }?.title ?? String(localized: "Commands") }

        enum Effect: Equatable { case stay, close, run(String) }

        mutating func highlight(_ id: String) {
            if let index = rows.firstIndex(where: { $0.id == id }) { selection = index }
        }

        mutating func handle(_ input: String) -> Effect {
            let entries = rows
            let index: Int
            if let match = entries.firstIndex(where: { $0.key == input }) {
                // h/j/k/l on Move Focus take precedence over list navigation.
                index = match
            } else {
                switch input {
                case "\u{04}", "\u{1b}", " ": return .close
                case "\u{7f}", "\u{08}", "\u{1b}[D", "\u{1b}OD":
                    let previous = page
                    page = String(page.dropLast())
                    highlight(previous)
                    return .stay
                case "k", "\u{1b}[A", "\u{1b}OA": selection = max(0, selection - 1); return .stay
                case "j", "\u{1b}[B", "\u{1b}OB": selection = min(entries.count - 1, selection + 1); return .stay
                case "\u{1b}[C", "\u{1b}OC":
                    guard definition.hasChildren(entries[selection].id) else { return .stay }
                    index = selection
                case "\r", "\n": index = selection
                default: return .stay
                }
            }
            let path = entries[index].id
            guard definition.hasChildren(path) else { return .run(path) }
            page = path
            selection = 0
            return .stay
        }
    }
}
