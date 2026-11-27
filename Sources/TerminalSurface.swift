import CoreText
import OSLog
import SwiftTerm
import SwiftUI
import os

#if os(macOS)
import AppKit
import Carbon
private typealias NativeFont = NSFont
private typealias NativeColor = NSColor
#else
import UIKit
private typealias NativeFont = UIFont
private typealias NativeColor = UIColor
#endif

enum WorkspaceTheme {
    private static let fontSize: CGFloat = 18
    private static let terminalBackground = NativeColor(red: 16.0 / 255, green: 17.0 / 255, blue: 20.0 / 255, alpha: 1)
    #if os(macOS)
    static let terminal = SwiftUI.Color(nsColor: terminalBackground)
    #else
    static let terminal = SwiftUI.Color(uiColor: terminalBackground)
    #endif
    static let text = SwiftUI.Color(hex: 0xf0f1f3)
    static let secondary = SwiftUI.Color(hex: 0xa9b0bc)
    static let accent = SwiftUI.Color(hex: 0x9dc3e7)
    static let online = SwiftUI.Color(hex: 0xb5bd68)

    private static let colors: [UInt32] = [
        0x1d1f21, 0xcc6666, 0xb5bd68, 0xf0c674, 0x81a2be, 0xb294bb, 0x8abeb7, 0xc5c8c6,
        0x666666, 0xd54e53, 0xb9ca4a, 0xe7c547, 0x7aa6da, 0xc397d8, 0x70c0b1, 0xeaeaea
    ]

    @ViewBuilder
    static var windowBackground: some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            Color.clear
                .glassEffect(.regular, in: Rectangle())
                .overlay(terminal.opacity(0.82))
        } else {
            terminal
        }
        #else
        terminal
        #endif
    }

    @MainActor
    static func configure(_ view: TerminalView) {
        view.font = terminalFont
        view.glyphFallbackProvider = nerdFont
        view.nativeBackgroundColor = terminalBackground
        #if os(macOS)
        if #available(macOS 26, *) {
            // The window supplies the background for default terminal cells.
            view.backgroundOpacity = 0
        }
        #endif
        view.nativeForegroundColor = NativeColor.white
        view.caretColor = NativeColor.white
        view.installColors(colors.map {
            SwiftTerm.Color(red8: UInt16(($0 >> 16) & 255), green8: UInt16(($0 >> 8) & 255), blue8: UInt16($0 & 255))
        })
        #if os(iOS)
        view.inputAccessoryView = nil
        #endif
    }

    @MainActor
    private static let terminalFont: NativeFont = {
        let base = NativeFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        guard let chinese = NativeFont(name: "PingFangSC-Regular", size: fontSize) else { return base }
        let cascade = [CTFontCopyFontDescriptor(chinese as CTFont)]
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontCascadeListAttribute: cascade] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base as CTFont, fontSize, nil, descriptor) as NativeFont
    }()

    private static let nerdFont: NerdGlyphs? = {
        guard let url = Bundle.main.url(forResource: "SymbolsNerdFontMono-Regular", withExtension: "ttf"),
              let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first else { return nil }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return NerdGlyphs(descriptor: descriptor)
    }()

}

/// SwiftTerm consults this on either render path, including its Metal render thread.
private final class NerdGlyphs: TerminalGlyphFallbackProvider, @unchecked Sendable {
    let generation: UInt64 = 0
    private let descriptor: CTFontDescriptor
    private let coverage: CharacterSet
    private let fonts = OSAllocatedUnfairLock(initialState: [CGFloat: CTFont]())

    init(descriptor: CTFontDescriptor) {
        self.descriptor = descriptor
        coverage = CTFontCopyCharacterSet(CTFontCreateWithFontDescriptor(descriptor, 18, nil)) as CharacterSet
    }

    func placementPolicy(for scalar: Unicode.Scalar) -> TerminalGlyphPlacementPolicy? {
        guard scalar.properties.generalCategory == .privateUse, coverage.contains(scalar) else { return nil }
        let placement: TerminalGlyphPlacementPolicy.Placement =
            (0xe0b0...0xe0b3).contains(scalar.value) ? .stretch : .icon
        return TerminalGlyphPlacementPolicy(placement: placement)
    }

    func fallbackFont(forPointSize size: CGFloat) -> CTFont? {
        fonts.withLock { cache in
            if let font = cache[size] { return font }
            let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            cache[size] = font
            return font
        }
    }
}

private extension SwiftUI.Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

@MainActor
final class MetalTerminalView: TerminalView {
    var onRenderer: ((String) -> Void)?
    private var attemptedMetal = false

    #if os(macOS)
    private lazy var spcInputSource = SPCInputSource(terminal: self)
    private var preedit: TerminalPreeditView?
    private(set) var suppressUncommittedInput = false

    func handleSPCInputSource(_ event: InputMethodEvent) { spcInputSource.handle(event) }
    func resetSPCInputSource() { spcInputSource.reset() }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let startsChineseComposition = !hasMarkedText() && Self.isChineseInputSource
        let existingSubviews = startsChineseComposition ? Set(subviews.map(ObjectIdentifier.init)) : []

        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        guard hasMarkedText() else {
            removePreedit()
            return
        }
        if startsChineseComposition {
            // SwiftTerm still owns the marked text and keyboard routing. Use an
            // opaque preview so the terminal's block cursor cannot cover it.
            for case let overlay as NSTextView in subviews where !existingSubviews.contains(ObjectIdentifier(overlay)) {
                overlay.isHidden = true
            }
            let preview = TerminalPreeditView(frame: .zero)
            preview.identifier = NSUserInterfaceItemIdentifier("TerminalPreedit")
            preview.clipsToBounds = true
            addSubview(preview, positioned: .above, relativeTo: nil)
            preedit = preview
        }
        guard let preedit, let marked = attributedSubstring(forProposedRange: markedRange(), actualRange: nil) else {
            return
        }
        preedit.update(marked, font: font, selection: selectedRange)
        refreshPreeditPosition()
    }

    override func selectedRange() -> NSRange {
        if let preedit, hasMarkedText() { return preedit.selection }
        return super.selectedRange()
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let preedit, !preedit.isHidden, hasMarkedText(), let window else {
            return super.firstRect(forCharacterRange: range, actualRange: actualRange)
        }
        actualRange?.pointee = range
        return window.convertToScreen(convert(preedit.frame, to: nil))
    }

    override func interpretKeyEvents(_ eventArray: [NSEvent]) {
        let wasSuppressing = suppressUncommittedInput
        // An unhandled IME command can fall through to SwiftTerm's terminal
        // key bindings. Suppress that input only during this AppKit dispatch.
        if preedit != nil, hasMarkedText() { suppressUncommittedInput = true }
        defer { suppressUncommittedInput = wasSuppressing }
        super.interpretKeyEvents(eventArray)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let wasSuppressing = suppressUncommittedInput
        suppressUncommittedInput = false
        defer { suppressUncommittedInput = wasSuppressing }
        super.insertText(string, replacementRange: replacementRange)
        removePreedit()
    }

    override func unmarkText() {
        super.unmarkText()
        removePreedit()
    }

    override func paste(_ sender: Any) {
        super.paste(sender)
        if !hasMarkedText() { removePreedit() }
    }

    func refreshPreeditPosition() {
        guard let preedit else { return }
        guard hasMarkedText() else {
            removePreedit()
            return
        }
        let previous = preedit.frame
        let wasHidden = preedit.isHidden
        preedit.position(at: caretFrame, inside: bounds)
        guard preedit.frame != previous || preedit.isHidden != wasHidden else { return }
        inputContext?.invalidateCharacterCoordinates()
    }

    private func removePreedit() {
        preedit?.removeFromSuperview()
        preedit = nil
    }

    private static var isChineseInputSource: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages),
              let languages = Unmanaged<CFArray>.fromOpaque(property).takeUnretainedValue() as? [String] else {
            return false
        }
        return languages.contains { tag in
            let code = Locale(identifier: tag).language.languageCode?.identifier
            return code == "zh" || code == "cmn" || code == "yue"
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            window.tabbingMode = .disallowed
            if #available(macOS 26, *) {
                window.isOpaque = false
                window.backgroundColor = .clear
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
            }
            activateMetal()
            window.makeFirstResponder(self)
        } else {
            resetSPCInputSource()
        }
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { activateMetal() }
    }
    #endif

    private func activateMetal() {
        guard !attemptedMetal else { return }
        attemptedMetal = true
        do {
            try setUseMetal(true)
            onRenderer?(isUsingMetalRenderer ? "Metal" : "CoreGraphics")
            Logger(subsystem: "dev.erhux.client", category: "Rendering").notice(
                "SwiftTerm renderer: \(self.isUsingMetalRenderer ? "Metal" : "CoreGraphics", privacy: .public)"
            )
        } catch {
            onRenderer?("CoreGraphics")
            Logger(subsystem: "dev.erhux.client", category: "Rendering").error(
                "Metal initialization failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}

#if os(macOS)
private final class TerminalPreeditView: NSView {
    private let horizontalPadding: CGFloat = 5
    private var line: CTLine?
    private var textWidth: CGFloat = 0
    private var ascent: CGFloat = 0
    private var descent: CGFloat = 0
    private(set) var selection = NSRange(location: 0, length: 0)

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ marked: NSAttributedString, font: NSFont, selection: NSRange) {
        let location = min(selection.location, marked.length)
        self.selection = NSRange(location: location, length: min(selection.length, marked.length - location))

        let display = NSMutableAttributedString(attributedString: marked)
        display.addAttributes([.font: font, .foregroundColor: NSColor.white],
                              range: NSRange(location: 0, length: display.length))
        let line = CTLineCreateWithAttributedString(display)
        self.line = line
        textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        needsDisplay = true
    }

    func position(at caret: NSRect, inside area: NSRect) {
        isHidden = area.width <= 2 * horizontalPadding || !area.intersects(caret)
        guard !isHidden else { return }
        let width = min(area.width, ceil(max(caret.width, textWidth) + 2 * horizontalPadding))
        let height = min(area.height, ceil(max(caret.height, ascent + descent + 4)))
        frame = NSRect(
            x: max(area.minX, min(caret.minX, area.maxX - width)),
            y: max(area.minY, min(caret.midY - height / 2, area.maxY - height)),
            width: width, height: height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        // An ancestor's redraw can include an area larger than this view.
        let background = bounds.intersection(dirtyRect)
        guard !background.isEmpty else { return }
        NSColor(srgbRed: 0.13, green: 0.18, blue: 0.25, alpha: 1).setFill()
        background.fill()
        guard let line, let context = NSGraphicsContext.current?.cgContext else { return }

        let start = CTLineGetOffsetForStringIndex(line, selection.location, nil)
        let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(selection), nil)
        let visibleWidth = bounds.width - 2 * horizontalPadding
        let scroll = max(0, max(start, end) - visibleWidth)
        let origin = horizontalPadding - scroll
        let baseline = (bounds.height - ascent - descent) / 2 + descent

        context.saveGState()
        context.clip(to: bounds.insetBy(dx: horizontalPadding - 1, dy: 0))
        if selection.length > 0 {
            NSColor(srgbRed: 0.26, green: 0.37, blue: 0.52, alpha: 1).setFill()
            NSRect(x: origin + min(start, end), y: 2,
                   width: abs(end - start), height: bounds.height - 4).fill()
        }
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: origin, y: baseline)
        CTLineDraw(line, context)
        if selection.length == 0 {
            NSColor.white.setFill()
            NSRect(x: origin + start, y: 3, width: 1, height: bounds.height - 6).fill()
        }
        context.restoreGState()
    }
}

struct TerminalSurface: NSViewRepresentable {
    let terminal: MetalTerminalView

    func makeNSView(context: Context) -> MetalTerminalView { terminal }
    func updateNSView(_ view: MetalTerminalView, context: Context) {}
}
#else
struct TerminalSurface: UIViewRepresentable {
    let terminal: MetalTerminalView

    func makeUIView(context: Context) -> MetalTerminalView { terminal }
    func updateUIView(_ view: MetalTerminalView, context: Context) {}
}
#endif
