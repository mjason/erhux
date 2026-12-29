import CoreText
import SwiftUI

struct NativeTerminalStatusBar: View {
    let snapshot: NativeStatusSnapshot
    let session: TerminalSession
    let voice: VoiceInput
    var split: ((UInt64, Bool) -> Void)?
    @State private var details: Details?

    @State private var name = ""
    @State private var renameID: UInt64?
    @State private var closeID: UInt64?

    private enum Details: Hashable, Identifiable {
        case connection
        case tab(UInt64)

        var id: Self { self }
    }

    var body: some View {
        GeometryReader { geometry in
            row(in: geometry.size)
        }
        #if os(iOS)
        .font(.subheadline)
        #else
        .font(.caption)
        #endif
        .popover(item: $details, arrowEdge: .bottom) { detail in
            detailView(detail)
                .padding(14)
                .frame(minWidth: 186, maxWidth: 320, alignment: .leading)
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: snapshot.version.epoch) { _, _ in
            details = nil
            closeID = nil
            renameID = nil
        }
        .alert("Rename Tab", isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } }), presenting: renameID) { id in
            TextField("Name", text: $name)
            Button("Rename") { change(id, .rename(name)) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.unicodeScalars.count > 256)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Close this terminal and its running processes?", isPresented: Binding(
            get: { closeID != nil }, set: { if !$0 { closeID = nil } }), titleVisibility: .visible, presenting: closeID
        ) { id in
            Button("Close Tab", role: .destructive) { change(id, .close) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal Status Bar")
    }

    private func row(in size: CGSize) -> some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    StatusGlassGroup {
                        HStack(spacing: 5) {
                            ForEach(Array(snapshot.tabs.enumerated()), id: \.element.id) { index, tab in
                                let button = tabButton(tab, index: index, height: size.height,
                                                       maxWidth: tabWidth(in: size.width))
                                if snapshot.canMoveTab {
                                    button.tabHandle(TabMovement.terminal, select: {
                                        session.chooseTab(tab.id, epoch: snapshot.version.epoch)
                                    }) {
                                        TabMovement.terminalDrag = .init(owner: session.connectionID,
                                                                         epoch: snapshot.version.epoch, id: tab.id)
                                    }
                                    .modifier(TabDropEdge(type: TabMovement.terminal, scroll: { after in
                                        let next = index + (after ? 1 : -1)
                                        if snapshot.tabs.indices.contains(next) { proxy.scrollTo(snapshot.tabs[next].id) }
                                    }, dropped: { after in
                                        guard let drag = TabMovement.terminalDrag,
                                              drag.owner == session.connectionID, drag.epoch == snapshot.version.epoch,
                                              drag.id != tab.id,
                                              snapshot.tabs.contains(where: { $0.id == drag.id }),
                                              session.tabStyles.style(snapshot, drag.id).pinned == session.tabStyles.style(snapshot, tab.id).pinned
                                        else { return false }
                                        TabMovement.terminalDrag = nil
                                        change(drag.id, .move(anchor: tab.id, after: after))
                                        return true
                                    }))
                                } else { button }
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                }
                .scrollIndicators(.hidden)
                .clipped()
                .onChange(of: snapshot.activeTabID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: snapshot.tabs.map(\.id)) { _, _ in
                    if let id = snapshot.activeTabID { proxy.scrollTo(id) }
                }
            }
            StatusGlassGroup {
                HStack(spacing: 5) {
                    if voice.phase == .minimized {
                        VoiceRestoreButton(voice: voice, compact: size.width < 600)
                    }
                    #if os(iOS)
                    if snapshot.tabs.count > 1 { tabMenu }
                    if session.supportsMonitor {
                        monitorButton(height: size.height, summary: size.width >= 680 && voice.phase != .minimized ? snapshot.metrics : nil)
                    }
                    #else
                    if session.supportsMonitor {
                        monitorButton(height: size.height, summary: size.width >= 720 && voice.phase != .minimized ? snapshot.metrics : nil)
                    } else if size.width >= 720, voice.phase != .minimized, let metrics = snapshot.metrics {
                        Text(verbatim: metrics)
                            .monospacedDigit()
                            .foregroundStyle(WorkspaceTheme.secondary)
                            .accessibilityLabel("Host resources \(metrics)")
                    }
                    if size.width >= 460 { spcButton(height: size.height) }
                    #endif
                    connectionButton(height: size.height, width: size.width)
                }
            }
            .lineLimit(1)
            .layoutPriority(1)
            .padding(.trailing, 2)
        }
    }

    private func tabWidth(in width: CGFloat) -> CGFloat {
        #if os(iOS)
        return min(max(144, width * 0.28), max(60, width - 110))
        #else
        return max(60, width * 0.55)
        #endif
    }

    #if os(iOS)
    private var tabMenu: some View {
        Menu {
            ForEach(Array(snapshot.tabs.enumerated()), id: \.element.id) { index, tab in
                Button {
                    session.chooseTab(tab.id, epoch: snapshot.version.epoch)
                } label: {
                    Text(verbatim: "\(index + 1)  \(snapshot.tabTitle(at: index))")
                    if tab.id == snapshot.activeTabID { Image(systemName: "checkmark") }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "list.bullet")
                Text(snapshot.tabs.count, format: .number).monospacedDigit()
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .disabled(session.selectingTabID != nil)
        .accessibilityLabel("All Tabs (\(snapshot.tabs.count))")
    }
    #endif

    private func change(_ id: UInt64, _ action: TerminalTabAction) {
        session.changeTab(id, epoch: snapshot.version.epoch, action: action)
    }

    private func tabButton(_ tab: NativeStatusSnapshot.Tab, index: Int, height: CGFloat, maxWidth: CGFloat) -> some View {
        let title = snapshot.tabTitle(at: index)
        let selected = snapshot.activeTabID == tab.id
        let selecting = session.selectingTabID == tab.id
        let partner = session.splitPartner?.keyboardTabStatus
        let inOtherPane = !selected && partner?.session == snapshot.session && partner?.activeTabID == tab.id
        let activity = tab.activity
        let subtitle = tab.processName == title ? nil : tab.processName
        let description = [subtitle, tab.cwd, activity?.description].compactMap { $0 }.joined(separator: " · ")
        return Button {
            session.chooseTab(tab.id, epoch: snapshot.version.epoch)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(index + 1, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(selected ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                let style = session.tabStyles.style(snapshot, tab.id)
                if inOtherPane {
                    Image(systemName: "rectangle.split.2x1.fill").foregroundStyle(WorkspaceTheme.accent)
                        .accessibilityLabel("Other Pane")
                } else if let symbol = style.icon ?? (style.pinned ? "pin.fill" : nil) {
                    Image(systemName: symbol).foregroundStyle(style.tint)
                } else {
                    TerminalStatusIcon(icon: TerminalProcessIcon(processName: tab.processName))
                        .foregroundStyle(style.tint)
                }
                if style.pinned && style.icon != nil { Image(systemName: "pin.fill").font(.caption2) }
                Text(verbatim: title)
                    .truncationMode(.middle)
                if selecting {
                    loadingIndicator
                } else if let activity {
                    activityIndicator(activity)
                }
            }
            .lineLimit(1)
            .fontWeight(selected ? .semibold : .regular)
            .padding(.horizontal, 8)
            #if os(iOS)
            .frame(minWidth: 44, maxWidth: maxWidth, minHeight: height - 10, maxHeight: height - 10)
            .fixedSize(horizontal: true, vertical: false)
            .background(selected ? WorkspaceTheme.accent.opacity(0.23) : Color.clear, in: Capsule())
            .foregroundStyle(selected ? WorkspaceTheme.text : WorkspaceTheme.secondary)
            #else
            .frame(minWidth: 44, maxWidth: maxWidth, minHeight: height - 4, maxHeight: height - 4)
            .fixedSize(horizontal: true, vertical: false)
            .modifier(StatusCapsule(tint: selected ? WorkspaceTheme.accent.opacity(0.28) : nil))
            #endif
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(session.selectingTabID != nil)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selecting ? String(localized: "Switching") : description)
        .help(description.isEmpty ? title : "\(title) · \(description)")
        .contextMenu {
            let styles = session.tabStyles
            let style = styles.style(snapshot, tab.id)
            if let split {
                Button("Split Right", systemImage: "rectangle.split.2x1") { split(tab.id, false) }
                    .disabled(snapshot.tabs.count < 2)
                Button("Split Below", systemImage: "rectangle.split.1x2") { split(tab.id, true) }
                    .disabled(snapshot.tabs.count < 2)
                Divider()
            }
            Button(style.pinned ? "Unpin Tab" : "Pin Tab", systemImage: style.pinned ? "pin.slash" : "pin") {
                styles.edit(snapshot, tab.id) { $0.pinned.toggle() }
            }
            Menu("Tab Appearance", systemImage: "paintpalette") {
                ForEach(TerminalTabStyles.Icon.allCases, id: \.self) { icon in
                    Button { styles.edit(snapshot, tab.id) { $0.symbol = icon } } label: {
                        Label(icon.title, systemImage: icon.rawValue)
                    }
                }
                Divider()
                ForEach(TerminalTabStyles.Tint.allCases, id: \.self) { color in
                    Button { styles.edit(snapshot, tab.id) { $0.color = color } } label: {
                        Label(color.title, systemImage: style.color == color ? "checkmark.circle.fill" : "circle.fill")
                            .foregroundStyle(color.color)
                    }
                }
            }
            if snapshot.canMoveTab {
                if index > 0, styles.style(snapshot, snapshot.tabs[index - 1].id).pinned == style.pinned {
                    Button("Move Left", systemImage: "arrow.left") {
                        change(tab.id, .move(anchor: snapshot.tabs[index - 1].id, after: false))
                    }
                }
                if index + 1 < snapshot.tabs.count, styles.style(snapshot, snapshot.tabs[index + 1].id).pinned == style.pinned {
                    Button("Move Right", systemImage: "arrow.right") {
                        change(tab.id, .move(anchor: snapshot.tabs[index + 1].id, after: true))
                    }
                }
                Button("Rename Tab", systemImage: "pencil") { name = title; renameID = tab.id }
                Button("Close Tab", systemImage: "xmark", role: .destructive) { closeID = tab.id }.disabled(style.pinned)
                Divider()
            }
            Button("Tab Details", systemImage: "info.circle") { details = .tab(tab.id) }
            if let path = tab.cwd {
                Button("Copy Full Path", systemImage: "doc.on.doc") {
                    TerminalSession.copyText(path)
                }
            }
        }
    }

    private func monitorButton(height: CGFloat, summary: String?) -> some View {
        Button(action: session.toggleMonitor) {
            HStack(spacing: 4) {
                if let summary {
                    Text(verbatim: summary).monospacedDigit().font(.caption)
                } else {
                    Image(systemName: "waveform.path.ecg")
                }
            }
            .foregroundStyle(session.monitor == nil ? WorkspaceTheme.secondary : WorkspaceTheme.accent)
            .frame(minWidth: height, minHeight: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Resource Monitor")
        .accessibilityValue(snapshot.metrics ?? "")
        .help("Resource Monitor")
    }

    private func spcButton(height: CGFloat) -> some View {
        Button {
            session.openSPC()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: "Ctrl-D").monospaced()
                Text(verbatim: "SPC").foregroundStyle(WorkspaceTheme.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: height - 4)
            .modifier(StatusCapsule())
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open SPC Menu")
        .help("Open SPC Menu (Ctrl-D)")
    }

    private func connectionButton(height: CGFloat, width: CGFloat) -> some View {
        let summary = [snapshot.session, session.statusLabel, session.renderer, snapshot.metrics ?? "",
                       session.isUploadingAttachment ? String(localized: "Uploading Attachment") : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            details = .connection
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                #if os(iOS)
                Image(systemName: "link")
                    .foregroundStyle(WorkspaceTheme.online)
                    .frame(width: 28)
                #else
                if !snapshot.session.isEmpty {
                    Text(verbatim: snapshot.session)
                        .truncationMode(.middle)
                        .frame(maxWidth: width >= 520 ? 96 : 50)
                }
                TerminalStatusIcon(icon: .symbol("link"))
                    .foregroundStyle(WorkspaceTheme.online)
                if width >= 380 {
                    Text(session.statusLabel)
                        .foregroundStyle(WorkspaceTheme.online)
                        .frame(maxWidth: 96)
                }
                if !session.renderer.isEmpty, width >= 310 {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        TerminalStatusIcon(icon: .symbol("cpu"))
                        Text(verbatim: session.renderer)
                    }
                        .foregroundStyle(WorkspaceTheme.secondary)
                }
                if session.isUploadingAttachment {
                    loadingIndicator
                }
                #endif
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            #if os(iOS)
            .frame(height: height - 10)
            #else
            .frame(height: height - 4)
            #endif
            .fixedSize(horizontal: true, vertical: false)
            .modifier(StatusCapsule())
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Connection Details")
        .accessibilityValue(summary)
        .help(summary)
    }

    private var loadingIndicator: some View {
        StatusIconSlot {
            ProgressView().controlSize(.mini)
        }
    }

    @ViewBuilder
    private func activityIndicator(_ activity: NativeStatusSnapshot.Activity) -> some View {
        switch activity.state {
        case .working:
            loadingIndicator
        case .blocked:
            TerminalStatusIcon(icon: .symbol("exclamationmark.circle.fill")).foregroundStyle(.orange)
        case .done:
            TerminalStatusIcon(icon: .symbol("checkmark.circle.fill")).foregroundStyle(WorkspaceTheme.online)
        case .error:
            TerminalStatusIcon(icon: .symbol("xmark.circle.fill")).foregroundStyle(.red)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private func detailView(_ detail: Details) -> some View {
        switch detail {
        case .connection:
            VStack(alignment: .leading, spacing: 8) {
                Label(session.statusLabel, systemImage: "link").font(.headline)
                if !snapshot.session.isEmpty { Label(snapshot.session, systemImage: "terminal") }
                if !session.renderer.isEmpty { Label(session.renderer, systemImage: "cpu") }
                if let metrics = snapshot.metrics { Label(metrics, systemImage: "chart.bar.xaxis") }
                if session.isUploadingAttachment {
                    ProgressView("Uploading Attachment").controlSize(.small)
                }
            }
        case .tab(let id):
            if let index = snapshot.tabs.firstIndex(where: { $0.id == id }) {
                let tab = snapshot.tabs[index]
                let title = snapshot.tabTitle(at: index)
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: title).font(.headline)
                    if let process = tab.processName, process != title {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            TerminalStatusIcon(icon: TerminalProcessIcon(processName: process))
                            Text(verbatim: process)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if let path = tab.cwd {
                        DirectoryDetails(path: path)
                    }
                    if let description = tab.activity?.description {
                        Text(verbatim: description).foregroundStyle(.secondary)
                    }
                    if tab.activity?.state == .working, let progress = tab.activity?.progress {
                        ProgressView(value: Double(progress), total: 100)
                    }
                }
            }
        }
    }

}

enum TerminalProcessIcon: Equatable {
    case symbol(String)
    case glyph(String)

    init(processName: String?) {
        let name = processName?.lowercased() ?? ""
        let versionedRuntime = name.wholeMatch(of: #/(pythonw?|pypy|ruby|jruby|lua|php)[0-9]+(?:\.[0-9]+)*/#)

        self = switch versionedRuntime.map({ String($0.1) }) ?? name {
        case "codex", "codex-code-mode": .symbol("sparkles")
        case "agy", "antigravity": .symbol("arrow.up.right.circle")
        case "claude": .symbol("asterisk")
        case "gemini": .symbol("sparkle")
        case "opencode": .symbol("chevron.left.forwardslash.chevron.right")
        case "copilot", "github-copilot": .glyph("\u{f4b8}")
        case "aider", "amp", "cursor-agent", "qwen", "qwen-code": .symbol("wand.and.stars")

        // Glyphs from the bundled ErhuX Terminal Nerd Font.
        case "python", "pythonw", "pypy", "ipython", "bpython", "uv", "uvx": .glyph("\u{f0320}")
        case "ruby", "jruby", "irb", "pry", "bundle", "bundler", "rake": .glyph("\u{f219}")
        case "node", "nodejs", "corepack": .glyph("\u{f0399}")
        case "npm", "npx": .glyph("\u{e71e}")
        case "pnpm": .glyph("\u{e865}")
        case "yarn": .glyph("\u{e8ec}")
        case "bun", "bunx": .glyph("\u{e76f}")
        case "deno": .glyph("\u{e7c0}")
        case "rustc", "rustup", "cargo": .glyph("\u{e7a8}")
        case "go", "gofmt", "gopls": .glyph("\u{e724}")
        case "swift", "swiftc", "swift-frontend": .glyph("\u{e755}")
        case "java", "javac", "jshell", "mvn", "gradle": .glyph("\u{e738}")
        case "lua", "luajit": .glyph("\u{e826}")
        case "php", "composer": .glyph("\u{e73d}")
        case "elixir", "iex", "mix": .glyph("\u{e7cd}")
        case "dotnet": .glyph("\u{e7c6}")
        case "zig": .glyph("\u{e8ef}")

        case "nvim", "neovim": .glyph("\u{e83a}")
        case "vim", "vi", "vim.basic", "vim.tiny", "view": .glyph("\u{e7c5}")
        case "emacs", "emacsclient": .glyph("\u{e7cf}")
        case "code", "code-insiders": .glyph("\u{e8da}")
        case "hx", "helix", "nano", "micro": .symbol("pencil.line")
        case "git", "git-lfs", "lazygit": .glyph("\u{e702}")
        case "gh": .glyph("\u{e709}")
        case "docker", "docker-compose": .glyph("\u{e7b0}")
        case "podman": .glyph("\u{e866}")
        case "kubectl", "k9s": .glyph("\u{e81d}")
        case "helm": .glyph("\u{e7fb}")
        case "psql", "pgcli": .glyph("\u{e76e}")
        case "mysql", "mycli": .glyph("\u{e704}")
        case "redis-cli": .glyph("\u{e76d}")
        case "sqlite3": .symbol("externaldrive")
        case "ssh", "scp", "sftp", "mosh", "mosh-client": .symbol("network")
        case "top", "htop", "btop", "nvtop": .symbol("chart.bar.xaxis")
        case "curl", "wget", "http", "https": .symbol("globe")
        case "less", "more", "bat", "man": .symbol("doc.text.magnifyingglass")
        default: .symbol("terminal")
        }
    }
}

private struct TerminalStatusIcon: View {
    let icon: TerminalProcessIcon
    @ScaledMetric(relativeTo: .caption) private var glyphSize: CGFloat = 15

    var body: some View {
        StatusIconSlot {
            switch icon {
            case .symbol(let name):
                Image(systemName: name).font(.caption)
            case .glyph(let value):
                let font = WorkspaceTheme.terminalIconFont(size: glyphSize)
                let line = CTLineCreateWithAttributedString(NSAttributedString(
                    string: value, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
                ))
                // Position the visible glyph independently of the font's line spacing.
                let glyphCenter = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).midY
                let text: Text = Text(verbatim: value).font(Font(font))
                text.alignmentGuide(.statusIconCenter) { $0[.firstTextBaseline] - glyphCenter }
            }
        }
        .fontWeight(.regular)
    }
}

private struct StatusIconSlot<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @ScaledMetric(relativeTo: .caption) private var iconSize: CGFloat = 14
    @ScaledMetric(relativeTo: .caption) private var capHeight = WorkspaceTheme.captionCapHeight

    var body: some View {
        Color.clear
            .frame(width: iconSize, height: iconSize)
            .overlay(alignment: Alignment(horizontal: .center, vertical: .statusIconCenter), content: content)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHeight / 2 }
            .accessibilityHidden(true)
    }
}

private extension VerticalAlignment {
    enum StatusIconCenter: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }

    static let statusIconCenter = VerticalAlignment(StatusIconCenter.self)
}

private struct StatusGlassGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26, iOS 26, *) {
            GlassEffectContainer(spacing: 2, content: content)
        } else {
            content()
        }
    }
}

private struct StatusCapsule: ViewModifier {
    var tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26, iOS 26, *) {
            content.glassEffect(.regular.tint(tint).interactive(), in: Capsule())
        } else {
            content.glassPanel(in: Capsule())
        }
    }
}

extension NativeStatusSnapshot.Activity {
    var description: String? {
        let label: String
        switch state {
        case .working: label = String(localized: "Working")
        case .blocked: label = String(localized: "Waiting for Input")
        case .done: label = String(localized: "Completed")
        case .error: label = String(localized: "Error")
        case nil: return nil
        }
        let percentage = progress.map { "\($0.formatted(.percent.scale(1)))" }
        return [app, reason ?? label, percentage, message].compactMap { $0 }.joined(separator: " · ")
    }
}
