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

    func close() {
        if let primarySession, let second {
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
        let terminal = TerminalSession(name: state.session)
        second = terminal
        primary.splitPartner = terminal
        terminal.splitPartner = primary
        terminal.connect(profile: remote.profile, token: remote.token)
    }

    func attached(_ session: TerminalSession) {
        guard second === session, let state = session.nativeStatus, let target = waiting else { return }
        guard state.session == session.name, state.tabs.contains(where: { $0.id == target }) else {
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
            primary.followUps.pause()
            second?.followUps.pause()
            focusedSecond = other && second != nil
        }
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
            let stack = pair.stacked || size.width < 640
            let split = pair.second != nil && !pair.maximized
            let length = max(1, (stack ? size.height : size.width) - 1)
            let top = (length * pair.ratio).rounded()
            let firstSize =
                split
                ? (stack ? CGSize(width: size.width, height: top) : CGSize(width: top, height: size.height)) : size
            let secondSize =
                split
                ? (stack
                    ? CGSize(width: size.width, height: length - top)
                    : CGSize(width: length - top, height: size.height)) : size
            ZStack(alignment: .topLeading) {
                pane(primary, other: false, size: firstSize) { first() }
                if let secondary = pair.second {
                    pane(secondary, other: true, size: secondSize) {
                        ZStack {
                            other(secondary)
                            if let error = pair.failure ?? secondary.tabSelectionError {
                                Text(error).foregroundStyle(.orange).padding()
                            } else if secondary.state.canConnect {
                                Button("Reconnect") {
                                    if let remote = primary.reviewRemote {
                                        secondary.connect(profile: remote.profile, token: remote.token)
                                    }
                                }.buttonStyle(.bordered)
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
                            let minFraction = min(0.48, (stack ? 148 : 276) / length)
                            pair.ratio = min(1 - minFraction, max(minFraction, (top + delta) / length))
                        }.frame(width: stack ? size.width : 1, height: stack ? 1 : size.height)
                            .offset(x: stack ? 0 : top, y: stack ? top : 0)
                    }
                }
            }
        }
    }

    private func pane<Content: View>(
        _ session: TerminalSession, other: Bool, size: CGSize, @ViewBuilder content: () -> Content
    ) -> some View {
        let hidden = pair.maximized && pair.focusedSecond != other
        return VStack(spacing: 0) {
            if pair.second != nil { controls(session, other: other) }
            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .disabled(other && pair.waiting != nil)
                .modifier(TerminalDrop(pair: pair, primary: primary, other: other))
        }
        .frame(width: max(1, size.width), height: max(1, size.height), alignment: .top)
        .clipped()
        .opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).accessibilityHidden(hidden)
        .simultaneousGesture(
            TapGesture().onEnded {
                if pair.second != nil { pair.focus(other, primary: primary) }
            })
    }

    private func controls(_ session: TerminalSession, other: Bool) -> some View {
        let focused = pair.focusedSecond == other
        let status = session.nativeStatus
        let title = status?.tabs.first(where: { $0.id == status?.activeTabID })?.title ?? session.name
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
                    Circle().fill(focused ? WorkspaceTheme.accent : .secondary).frame(width: 7, height: 7)
                    Text(verbatim: title).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            Button("Smaller Text", systemImage: "minus.magnifyingglass") {
                TerminalPair.resize(session, to: session.terminal.font.pointSize - 1)
            }
            Button("Larger Text", systemImage: "plus.magnifyingglass") {
                TerminalPair.resize(session, to: session.terminal.font.pointSize + 1)
            }
            Button("Rotate Split", systemImage: pair.stacked ? "rectangle.split.2x1" : "rectangle.split.1x2") {
                pair.stacked.toggle()
            }
            Button(
                pair.maximized ? "Restore Split" : "Maximize",
                systemImage: pair.maximized
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            ) {
                pair.focus(other, primary: primary)
                pair.maximized.toggle()
            }
            if other {
                Button("Close Split", systemImage: "xmark") { pair.close() }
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
        .background(.white.opacity(focused ? 0.065 : 0.03))
    }
}

private struct TerminalPairButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            #if os(iOS)
                .frame(minWidth: 38, minHeight: 42)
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
