import SwiftUI

#if os(iOS)
struct TerminalKeyBar: View {
    let session: TerminalSession
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 17

    private struct Key: Identifiable {
        let id: String
        let accessibility: String
        let systemImage: String?
        let action: () -> Void

        init(_ label: String, _ accessibility: String, systemImage: String? = nil, action: @escaping () -> Void) {
            id = label
            self.accessibility = accessibility
            self.systemImage = systemImage
            self.action = action
        }
    }

    private var commands: [Key] {
        [
            Key("键盘", "显示或隐藏键盘", systemImage: "keyboard") {
                if session.terminal.isFirstResponder { _ = session.terminal.resignFirstResponder() }
                else { _ = session.terminal.becomeFirstResponder() }
            },
            Key("SPC", "SPC 菜单，Control D") { session.sendKey([4]) },
            Key("Esc", "Escape") { session.sendKey([27]) },
            Key("Tab", "Tab") { session.sendKey([9]) },
            Key("^C", "Control C") { session.sendKey([3]) }
        ]
    }

    private var arrows: [Key] {
        [
            Key("←", "左方向键", systemImage: "arrow.left", action: session.terminal.sendKeyLeft),
            Key("↑", "上方向键", systemImage: "arrow.up", action: session.terminal.sendKeyUp),
            Key("↓", "下方向键", systemImage: "arrow.down", action: session.terminal.sendKeyDown),
            Key("→", "右方向键", systemImage: "arrow.right", action: session.terminal.sendKeyRight)
        ]
    }

    var body: some View {
        let commands = self.commands
        let arrows = self.arrows
        ViewThatFits(in: .horizontal) {
            row(commands + arrows)
            VStack(spacing: 1) {
                row(commands)
                row(arrows)
            }
            VStack(spacing: 1) {
                row(Array(commands.prefix(3)))
                row(Array(commands.dropFirst(3)))
                row(arrows)
            }
            ScrollView(.horizontal) {
                row(commands + arrows)
            }
            .scrollIndicators(.hidden)
        }
        .buttonStyle(.plain)
        .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
        .padding(4)
        .glassPanel(in: RoundedRectangle(cornerRadius: 24))
        .frame(maxWidth: 720)
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain)
    }

    private func row(_ keys: [Key]) -> some View {
        HStack(spacing: 0) {
            ForEach(keys) { key in
                Button(action: key.action) {
                    Group {
                        if let image = key.systemImage {
                            Image(systemName: image)
                        } else {
                            Text(key.id)
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 10)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(key.accessibility)
            }
        }
    }
}
#endif
