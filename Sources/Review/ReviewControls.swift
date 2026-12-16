import SwiftUI

enum ReviewMetrics {
    #if os(macOS)
    static let hit: CGFloat = 36
    static let control: CGFloat = 31
    static let rowHeight: CGFloat = 26
    #else
    static let hit: CGFloat = 44
    static let control: CGFloat = 44
    static let rowHeight: CGFloat = 44
    #endif
    static let accent = WorkspaceTheme.accent
}

extension View {
    @ViewBuilder
    func reviewPathMenu<Actions: View>(
        _ path: String?, store: ReviewStore, directory: Bool = false,
        onDelete: (() -> Void)? = nil,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) -> some View {
        if let path {
            let name = (path as NSString).lastPathComponent
            contextMenu {
                if onDelete != nil {
                    ReviewFileActions(store: store, row: ReviewNode(id: path, dir: directory))
                }
                Section {
                    Button(directory ? String(localized: "Copy Folder Name") : String(localized: "Copy File Name"), systemImage: "textformat") {
                        TerminalSession.copyText(name)
                    }
                    if name != path {
                        Button("Copy Relative Path", systemImage: "folder") {
                            TerminalSession.copyText(path)
                        }
                    }
                    if let project = store.project {
                        Button("Copy Absolute Path", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                            TerminalSession.copyText(project.absolutePath(for: path))
                        }
                    }
                }
                actions()
                if let onDelete {
                    Section {
                        Button(role: .destructive, action: onDelete) {
                            if directory {
                                Label("Delete Folder…", systemImage: "trash")
                            } else {
                                Label("Delete File…", systemImage: "trash")
                            }
                        }
                    }
                }
            } preview: {
                HStack(alignment: .top, spacing: 10) {
                    if directory {
                        ReviewFileIcon.folder(expanded: false)
                    } else {
                        ReviewFileIcon.file(name)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        // Prefer wrapping between identifier components, keeping suffixes like 0955.rb intact.
                        Text(verbatim: name.replacingOccurrences(of: "_", with: "_\u{200B}"))
                            .font(.callout.weight(.semibold))
                            .accessibilityLabel(Text(verbatim: name))
                        if name != path {
                            Text(verbatim: (path as NSString).deletingLastPathComponent)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(width: 360, alignment: .leading)
            }
        } else {
            contextMenu(menuItems: actions)
        }
    }
}

struct ReviewSwitchItem: ToolbarContent {
    let reviewing: Bool
    var disabled = false
    let action: () -> Void

    var body: some ToolbarContent {
        #if os(iOS)
        if #available(iOS 26, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            let title = reviewing ? String(localized: "Back to Terminal") : String(localized: "Code Review")
            Button(action: action) {
                Image(systemName: reviewing ? "terminal" : "chevron.left.forwardslash.chevron.right")
                    .frame(width: ReviewMetrics.hit - 12, height: ReviewMetrics.control - 8)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(title).help(title)
            .keyboardShortcut("`", modifiers: .control)
            .disabled(disabled)
        }
    }
}

struct ReviewToolStyle: ButtonStyle {
    enum Kind { case icon, segment }
    var kind: Kind = .icon
    var active = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule()
        let highlighted = hovering || configuration.isPressed
        configuration.label
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(active ? ReviewMetrics.accent : highlighted ? Color.white : Color(white: 0.77))
            .frame(height: ReviewMetrics.control - (kind == .segment ? 6 : 0))
            .background(ReviewMetrics.accent.opacity(active && kind == .icon ? 0.13 : 0), in: shape)
            .background(Color.white.opacity(configuration.isPressed ? 0.15 : hovering ? 0.08 : 0), in: shape)
            .frame(height: kind == .segment ? ReviewMetrics.control : ReviewMetrics.hit)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.42)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.10), value: highlighted)
    }
}

struct ReviewSegments<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let symbol: (Value) -> String
    var badge: (Value) -> Int? = { _ in nil }
    let title: (Value) -> String
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(values, id: \.self) { value in
                Button {
                    if selection != value { selection = value }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: symbol(value))
                        if let count = badge(value) {
                            Text(count.formatted()).font(.caption.monospacedDigit().weight(.medium))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: ReviewMetrics.control - 6)
                    .background {
                        if selection == value {
                            Capsule()
                                .fill(ReviewMetrics.accent.opacity(0.16))
                                .matchedGeometryEffect(id: "selection", in: indicator)
                        }
                    }
                }
                .buttonStyle(ReviewToolStyle(kind: .segment, active: value == selection))
                .accessibilityLabel(title(value)).help(title(value))
                .accessibilityAddTraits(value == selection ? .isSelected : [])
            }
        }
        .padding(.horizontal, 3)
        .glassPanel(in: Capsule())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.17), value: selection)
    }
}

struct ReviewSearchField: View {
    let title: String
    @Binding var text: String
    var autofocus = false
    var submit: () -> Void = {}
    var dismiss: (() -> Void)?
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(focused ? ReviewMetrics.accent : Color.secondary)
            TextField(title, text: $text, prompt: Text(title).foregroundColor(Color(white: 0.57)))
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .autocorrectionDisabled()
                .focused($focused)
                .onSubmit(submit)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                #else
                .onExitCommand {
                    if let dismiss { dismiss() } else { text = ""; focused = false }
                }
                #endif
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                        .frame(width: ReviewMetrics.control, height: ReviewMetrics.control).contentShape(Rectangle())
                }.buttonStyle(WorkspaceRowStyle(radius: 22)).accessibilityLabel("Clear \(title)")
            }
        }
        .padding(.leading, 10).padding(.trailing, 5)
        .frame(height: ReviewMetrics.control)
        .background(.white.opacity(focused ? 0.085 : 0.05), in: shape)
        .overlay(shape.strokeBorder(focused ? ReviewMetrics.accent.opacity(0.8) : .white.opacity(0.105), lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { if autofocus { focused = true } }
    }
}
