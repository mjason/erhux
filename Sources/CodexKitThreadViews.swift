// Adapted from timazed/CodexKit, revision 02ac1f0503a70d0291a58358e465fa169021504d.
// Copyright (c) 2026 Timothy Zelinsky. See Resources/CodexKit-LICENSE.txt.
// Transcript typography and composer layout adapted from mjason/JohnnyBot (8e94db6).
import SwiftUI
import SwiftStreamingMarkdown

struct ThreadMessageBubble: View {
    let message: CodexMessage
    let streaming: Bool

    var body: some View {
        if message.isUser {
            HStack(alignment: .top, spacing: 0) {
                Spacer(minLength: 44)
                Text(verbatim: message.text)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 16))
                    .frame(maxWidth: 470, alignment: .trailing)
            }
        } else {
            VStack(alignment: .leading, spacing: 9) {
                Label("Codex", systemImage: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ThreadMarkdown(text: message.text, streaming: streaming)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ThreadComposer: View {
    @Bindable var workspace: CodexWorkspace
    @FocusState private var focused: Bool
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let running = workspace.activeTurn != nil
        let outline = RoundedRectangle(cornerRadius: 24, style: .continuous)
        HStack(spacing: 5) {
            TextField("给 Codex 发消息", text: $workspace.draft, axis: .vertical)
                .font(.body)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($focused)
                .frame(minHeight: 44)
            Button {
                if running { workspace.interrupt() }
                else { workspace.send() }
            } label: {
                Image(systemName: running ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.title.weight(.medium))
                    .symbolRenderingMode(.hierarchical)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(running ? "停止回复" : "发送消息")
            .buttonStyle(.plain)
            .disabled(!running && (workspace.sending || workspace.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
        .padding(.leading, 18)
        .padding(.trailing, 5)
        .padding(.vertical, 6)
        .glassPanel(in: outline)
        .overlay { composerBorder(outline).allowsHitTesting(false).accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func composerBorder(_ outline: RoundedRectangle) -> some View {
        if focused && scenePhase == .active {
            let wash = LinearGradient(colors: [
                Color(red: 0.53, green: 0.88, blue: 0.94),
                Color(red: 1, green: 0.86, blue: 0.64),
                Color(red: 0.99, green: 0.66, blue: 0.77)
            ], startPoint: .leading, endPoint: .trailing)
            outline.stroke(wash, lineWidth: 4).blur(radius: 4)
            outline.strokeBorder(wash, lineWidth: 1.5)
        } else {
            outline.strokeBorder(.secondary.opacity(0.25), lineWidth: 1)
        }
    }
}

private final class MessageSnapshots: ObservableObject, StreamedMarkdownSource {
    private let lock = NSLock()
    private var latest = ""
    private var writer: AsyncStream<String>.Continuation?

    var text: AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            writer?.finish()
            writer = continuation
            continuation.yield(latest)
        }
        return stream
    }

    func update(_ text: String) {
        lock.withLock {
            latest = text
            writer?.yield(text)
        }
    }
}

struct ThreadMarkdown: View {
    let text: String
    var streaming = false
    @StateObject private var snapshots = MessageSnapshots()
    #if os(macOS)
    private static let baseSize: CGFloat = 14
    #else
    private static let baseSize: CGFloat = 16
    #endif
    @ScaledMetric(relativeTo: .body) private var textSize: CGFloat = Self.baseSize
    private static let defaultConfig = makeConfig(textSize: baseSize)

    var body: some View {
        let config = textSize == Self.baseSize ? Self.defaultConfig : Self.makeConfig(textSize: textSize)
        Group {
            if streaming {
                StreamedMarkdownView(source: snapshots, config: config)
                    .onChange(of: text, initial: true) { _, value in snapshots.update(value) }
            } else {
                MarkdownView(text: text, config: config)
            }
        }
        .id(textSize)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func makeConfig(textSize: CGFloat) -> MarkdownRenderConfig {
        let body = fonts(size: textSize)
        let small = fonts(size: textSize * 0.9)
        let subheading = fonts(size: textSize * 1.08, weight: .semibold)
        let code = MDFont.monospacedSystemFont(ofSize: textSize * 0.9, weight: .regular)
        let surface = Color.primary.opacity(0.045)
        let border = Color.primary.opacity(0.10)

        return MarkdownRenderConfig(
            blockQuoteStyle: .init(textFonts: body, textColor: .secondary),
            headingStyle: .init(
                h1Font: fonts(size: textSize * 1.5, weight: .semibold),
                h2Font: fonts(size: textSize * 1.28, weight: .semibold),
                h3Font: subheading, h4Font: subheading, h5Font: subheading, h6Font: subheading,
                textColor: .primary
            ),
            orderedListStyle: .init(textFonts: body, textColor: .secondary),
            paragraphStyle: .init(textFonts: body, textColor: .primary),
            tableStyle: .init(
                textFonts: small, headerTextColor: .primary, regularTextColor: .primary,
                headerBackgroundColor: surface, borderColor: border, actionButtonColor: .secondary
            ),
            inlineStyle: .init(
                boldTextColor: .primary, linkTextFont: body.normal, linkTextColor: .accentColor,
                linkUnderlineStyle: .single, codeTextFont: code, codeTextColor: .primary,
                codeBackgroundColor: surface, codeUnderlineColor: .clear
            ),
            codeBlockConfig: .init(
                theme: .xcode, backgroundColor: surface, foregroundColor: .secondary,
                codeTextFonts: .init(normal: code, italic: nil, bold: nil, boldItalic: nil,
                                     preferredLetterSpacing: nil, preferredLineHeight: nil),
                chromeTextFonts: small
            ),
            blockSpacing: 12,
            thematicBreakColor: border
        )
    }

    private static func fonts(size: CGFloat, weight: MDFont.Weight = .regular) -> TextFonts {
        let normal = MDFont.systemFont(ofSize: size, weight: weight)
        let bold = MDFont.systemFont(ofSize: size, weight: .bold)
        return TextFonts(normal: normal, italic: italic(normal), bold: bold, boldItalic: italic(bold),
                         preferredLetterSpacing: nil, preferredLineHeight: nil)
    }

    private static func italic(_ font: MDFont) -> MDFont {
#if os(macOS)
        NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
#else
        let traits = font.fontDescriptor.symbolicTraits.union(.traitItalic)
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
#endif
    }
}
