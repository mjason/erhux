import SwiftUI

@MainActor @Observable final class TerminalPair {
    @ObservationIgnored private weak var primarySession: TerminalSession?
    var second: TerminalSession?
    var focusedSecond = false
    var stacked = false
    var ratio = 0.5
    var maximized = false
    var waiting: UInt64?
    var failure: String?

    struct Layout {
        let stacked: Bool
        let length, first, minimum: CGFloat

        init(size: CGSize, stacked preferred: Bool, ratio: CGFloat) {
            stacked = preferred || size.width < 640
            length = max(1, (stacked ? size.height : size.width) - 1)
            minimum = min(stacked ? 148 : 276, length * 0.5)
            // Clamp only for this frame. A temporary drawer or keyboard must not erase the chosen ratio.
            first = max(minimum, min(length - minimum, (length * ratio).rounded()))
        }

        func ratio(after delta: CGFloat) -> CGFloat {
            max(minimum, min(length - minimum, first + delta)) / length
        }
    }

    func close() {
        if let primarySession, let second {
            returnKeyboard(from: second, to: primarySession)
            second.followUps.pause()
            for item in second.followUps.items { primarySession.followUps.append(item.text, to: item.target) }
        }
        primarySession?.splitPartner = nil
        second?.splitPartner = nil
        primarySession = nil
        second?.close()
        second = nil
        focusedSecond = false
        maximized = false
        waiting = nil
        failure = nil
    }

    func open(_ target: UInt64, below: Bool, primary: TerminalSession) {
        guard let remote = primary.reviewRemote, let state = primary.nativeStatus,
            let alternative = state.tabs.first(where: { $0.id != target }),
            state.tabs.contains(where: { $0.id == target })
        else { return }
        primary.followUps.pause()
        if state.activeTabID == target { primary.selectTab(alternative.id, epoch: state.version.epoch) }
        if second?.state.canConnect == true { close() }
        primarySession = primary
        stacked = below
        maximized = false
        waiting = target
        failure = nil
        if let second {
            attached(second)
            return
        }
        let terminal = TerminalSession(name: state.session, tabStyles: primary.tabStyles)
        second = terminal
        primary.splitPartner = terminal
        terminal.splitPartner = primary
        terminal.connect(profile: remote.profile, token: remote.token)
    }

    func attached(_ session: TerminalSession) {
        guard second === session, let state = session.nativeStatus, let target = waiting else { return }
        guard state.session == session.name, state.tabs.contains(where: { $0.id == target }) else {
            waiting = nil
            failure = String(localized: "Task no longer available")
            return
        }
        if state.activeTabID == target {
            waiting = nil
            if let primarySession { focus(true, primary: primarySession) }
            #if os(macOS)
                session.terminal.window?.makeFirstResponder(session.terminal)
            #endif
            return
        }
        if session.selectingTabID == nil { session.selectTab(target, epoch: state.version.epoch) }
    }

    func focus(_ other: Bool, primary: TerminalSession) {
        if focusedSecond != other {
            if let second {
                returnKeyboard(from: focusedSecond ? second : primary, to: other ? second : primary)
            }
            primary.followUps.pause()
            second?.followUps.pause()
            focusedSecond = other && second != nil
        }
    }
    // Keep physical keystrokes on the visible pane, without taking focus
    // away from a sheet, the editor or a dismissed on-screen keyboard.
    private func returnKeyboard(from old: TerminalSession, to new: TerminalSession) {
        guard old !== new else { return }
        #if os(macOS)
            if let window = old.terminal.window, window.firstResponder === old.terminal {
                window.makeFirstResponder(new.terminal)
            }
        #else
            if old.terminal.isFirstResponder { _ = new.terminal.becomeFirstResponder() }
        #endif
    }

    static func resize(_ session: TerminalSession, to value: CGFloat) {
        let font = session.terminal.font
        let size = max(9, min(32, value))
        #if os(macOS)
            session.terminal.font = NSFontManager.shared.convert(font, toSize: size)
        #else
            session.terminal.font = font.withSize(size)
        #endif
    }
}

struct TerminalPairView<Primary: View, Secondary: View>: View {
    let pair: TerminalPair
    let primary: TerminalSession
    @ViewBuilder let first: () -> Primary
    @ViewBuilder let other: (TerminalSession) -> Secondary

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let layout = TerminalPair.Layout(size: size, stacked: pair.stacked, ratio: pair.ratio)
            let stack = layout.stacked
            let split = pair.second != nil && !pair.maximized
            let length = layout.length
            let top = layout.first
            let firstSize =
                split || (pair.maximized && pair.focusedSecond)
                ? (stack ? CGSize(width: size.width, height: top) : CGSize(width: top, height: size.height)) : size
            let secondSize =
                split || (pair.maximized && !pair.focusedSecond)
                ? (stack
                    ? CGSize(width: size.width, height: length - top)
                    : CGSize(width: length - top, height: size.height)) : size
            ZStack(alignment: .topLeading) {
                pane(primary, other: false, size: firstSize, canRotate: size.width >= 640) { first() }
                if let secondary = pair.second {
                    pane(secondary, other: true, size: secondSize, canRotate: size.width >= 640) {
                        ZStack {
                            other(secondary).disabled(pair.waiting != nil || pair.failure != nil)
                            if secondary.state.canConnect {
                                Button("Reconnect") {
                                    if let remote = primary.reviewRemote {
                                        secondary.connect(profile: remote.profile, token: remote.token)
                                    }
                                }.workspaceButtonStyle()
                            } else if let error = pair.failure ?? secondary.tabSelectionError {
                                HStack {
                                    Text(error).foregroundStyle(.orange)
                                    Button("Dismiss", systemImage: "xmark") {
                                        pair.waiting = nil
                                        pair.failure = nil
                                        secondary.tabSelectionError = nil
                                    }.buttonStyle(WorkbenchIconStyle()).labelStyle(.iconOnly)
                                }.padding(12).glassPanel(in: RoundedRectangle(cornerRadius: 16))
                            } else if pair.waiting != nil {
                                ProgressView()
                            }
                        }
                    }
                    .offset(x: !stack && split ? top + 1 : 0, y: stack && split ? top + 1 : 0)
                    .onChange(of: secondary.nativeStatus, initial: true) { _, _ in pair.attached(secondary) }
                    .onChange(of: secondary.pendingLink) { _, link in
                        if let link {
                            secondary.pendingLink = nil
                            pair.focus(true, primary: primary)
                            primary.pendingLink = link
                        }
                    }
                    if split {
                        WorkspaceDivider(vertical: !stack, reset: { pair.ratio = 0.5 }) { delta in
                            pair.ratio = layout.ratio(after: delta)
                        }.frame(width: stack ? size.width : 1, height: stack ? 1 : size.height)
                            .offset(x: stack ? 0 : top, y: stack ? top : 0)
                    }
                }
            }
        }
    }

    private func pane<Content: View>(
        _ session: TerminalSession, other: Bool, size: CGSize, canRotate: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        let hidden = pair.maximized && pair.focusedSecond != other
        return VStack(spacing: 0) {
            if pair.second != nil {
                if hidden {
                    #if os(iOS)
                        Color.clear.frame(height: 44)
                    #else
                        Color.clear.frame(height: 32)
                    #endif
                } else {
                    controls(session, other: other, canRotate: canRotate)
                }
            }
            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .modifier(TerminalDrop(pair: pair, primary: primary, other: other))
        }
        .frame(width: max(1, size.width), height: max(1, size.height), alignment: .top)
        .clipped()
        .opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).disabled(hidden).accessibilityHidden(hidden)
        .simultaneousGesture(
            TapGesture().onEnded {
                if pair.second != nil, !other || (pair.waiting == nil && pair.failure == nil) {
                    pair.focus(other, primary: primary)
                }
            })
    }

    private func controls(_ session: TerminalSession, other: Bool, canRotate: Bool) -> some View {
        let focused = pair.focusedSecond == other
        let status = session.keyboardTabStatus
        let index = status?.tabs.firstIndex(where: { $0.id == status?.activeTabID })
        let title = index.flatMap { status?.tabTitle(at: $0) } ?? session.name
        return HStack(spacing: 6) {
            Button {
                pair.focus(other, primary: primary)
                #if os(macOS)
                    session.terminal.window?.makeFirstResponder(session.terminal)
                #else
                    _ = session.terminal.becomeFirstResponder()
                #endif
            } label: {
                HStack {
                    if let index {
                        Text(index + 1, format: .number).font(.caption.bold()).monospacedDigit()
                            .frame(minWidth: 20, minHeight: 20)
                            .background(
                                (focused ? WorkspaceTheme.accent : Color.gray).opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 6))
                    }
                    Text(verbatim: title).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .help(title).disabled(other && (pair.waiting != nil || pair.failure != nil))
            Menu {
                Button("Smaller Text", systemImage: "minus.magnifyingglass") {
                    TerminalPair.resize(session, to: session.terminal.font.pointSize - 1)
                }
                Button("Larger Text", systemImage: "plus.magnifyingglass") {
                    TerminalPair.resize(session, to: session.terminal.font.pointSize + 1)
                }
                Divider()
                if !pair.maximized {
                    if canRotate {
                        Button(
                            "Rotate Split", systemImage: pair.stacked ? "rectangle.split.2x1" : "rectangle.split.1x2"
                        ) {
                            pair.stacked.toggle()
                        }
                    }
                    Button("Equalize Panes", systemImage: "equal") { pair.ratio = 0.5 }
                    if let id = session.splitPartner?.keyboardTabStatus?.activeTabID, let status {
                        Button("Swap Tabs", systemImage: "arrow.left.arrow.right") {
                            session.chooseTab(id, epoch: status.version.epoch)
                            pair.focus(other, primary: primary)
                        }.disabled(pair.waiting != nil || session.selectingTabID != nil)
                    }
                }
                if !other { Button("Close Split", systemImage: "rectangle") { pair.close() } }
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 28, minHeight: 28).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Pane Options").help("Pane Options")
            Button(
                pair.maximized ? "Restore Split" : "Maximize",
                systemImage: pair.maximized
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            ) {
                pair.focus(other, primary: primary)
                pair.maximized.toggle()
            }.help(pair.maximized ? "Restore Split" : "Maximize")
            if other {
                Button("Close Split", systemImage: "xmark") { pair.close() }.help("Close Split")
            }
        }
        .buttonStyle(TerminalPairButtonStyle()).labelStyle(.iconOnly)
        .foregroundStyle(focused ? WorkspaceTheme.accent : .secondary)
        .padding(.horizontal, 12)
        #if os(iOS)
            .frame(height: 44)
        #else
            .frame(height: 32)
        #endif
        .background(focused ? WorkspaceTheme.accent.opacity(0.09) : .white.opacity(0.025))
    }
}

private struct TerminalPairButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
            #else
                .frame(minWidth: 26, minHeight: 26)
            #endif
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : 0), in: Capsule())
            .contentShape(Rectangle())
    }
}

private struct TerminalDrop: ViewModifier {
    let pair: TerminalPair
    let primary: TerminalSession
    let other: Bool
    @State private var hover: Bool?
    #if os(iOS)
        @State private var height: CGFloat = 0
        private struct SplitDrop: DropDelegate {
            let height: CGFloat
            @Binding var hover: Bool?
            let commit: (Bool) -> Bool
            func dropUpdated(info: DropInfo) -> DropProposal? {
                let below = info.location.y > height * 0.66
                if hover != below { hover = below }
                return DropProposal(operation: .move)
            }
            func dropExited(info: DropInfo) { hover = nil }
            func performDrop(info: DropInfo) -> Bool {
                hover = nil
                return commit(info.location.y > height * 0.66)
            }
        }
    #endif
    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { geo in
                let size = geo.size
                if let below = hover {
                    let swap = pair.second != nil
                    RoundedRectangle(cornerRadius: 12).fill(WorkspaceTheme.accent.opacity(0.19))
                        .overlay {
                            Image(
                                systemName: swap
                                    ? "arrow.left.arrow.right" : below ? "rectangle.split.1x2" : "rectangle.split.2x1"
                            ).font(.largeTitle)
                        }
                        .frame(
                            width: swap || below ? size.width : size.width / 2,
                            height: !swap && below ? size.height / 2 : size.height
                        )
                        .offset(x: swap || below ? 0 : size.width / 2, y: !swap && below ? size.height / 2 : 0)
                        .allowsHitTesting(false)
                }
                #if os(macOS)
                    LocalTabTarget(type: TabMovement.terminal, tab: false) { point in
                        hover = point.map { $0.y > size.height * 0.66 }
                    } commit: { point in
                        hover = nil
                        _ = drop(point.y > size.height * 0.66)
                    }
                #endif
            }.allowsHitTesting(false)
        }
        #if os(iOS)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                height = $0
            }
            .onDrop(of: [TabMovement.terminal], delegate: SplitDrop(height: height, hover: $hover, commit: drop))
        #endif
    }
    private func drop(_ below: Bool) -> Bool {
        guard let drag = TabMovement.terminalDrag,
            let source = [primary, pair.second].compactMap({ $0 }).first(where: { $0.connectionID == drag.owner }),
            source.nativeStatus?.version.epoch == drag.epoch,
            source.nativeStatus?.session == primary.nativeStatus?.session
        else { return false }
        TabMovement.terminalDrag = nil
        if pair.second == nil {
            guard primary.nativeStatus?.tabs.count ?? 0 > 1 else { return false }
            pair.open(drag.id, below: below, primary: primary)
        } else if let second = pair.second {
            let destination = other ? second : primary
            let mate = other ? primary : second
            guard let snapshot = destination.nativeStatus, let previous = snapshot.activeTabID else { return false }
            if mate.nativeStatus?.activeTabID == drag.id, let state = mate.nativeStatus {
                mate.selectTab(previous, epoch: state.version.epoch)
            }
            destination.selectTab(drag.id, epoch: snapshot.version.epoch)
            pair.focus(other, primary: primary)
        }
        return true
    }
}
