import CoreText
import OSLog
import SwiftTerm
import SwiftUI
#if os(macOS)
import Carbon
#endif

@MainActor
final class MetalTerminalView: TerminalView {
    var onRenderer: ((String) -> Void)?
    private var openFile: ((String) -> Void)?
    func watchFilePaths(_ open: @escaping (String) -> Void) {
        openFile = open
        #if os(macOS)
        let tap = NSClickGestureRecognizer(target:self,action:#selector(fileTap))
        tap.delaysPrimaryMouseButtonEvents = false
        #else
        let tap = UITapGestureRecognizer(target:self,action:#selector(fileTap))
        tap.cancelsTouchesInView = false
        #endif
        addGestureRecognizer(tap)
    }
    @objc private func fileTap(_ sender: AnyObject) {
        #if os(macOS)
        guard NSEvent.modifierFlags.contains(.command),let tap = sender as? NSClickGestureRecognizer else{return}
        let point = tap.location(in:self)
        #else
        guard let tap = sender as? UITapGestureRecognizer else{return}
        let p = tap.location(in:self)
        let point = CGPoint(x:p.x-bounds.minX,y:p.y-bounds.minY)
        #endif
        let grid = terminalDimensions
        let size = getOptimalFrameSize().size
        guard size.height > 0,size.width > 0 else{return}
        let row = Int(point.y * CGFloat(grid.rows) / size.height)
        let col = Int(point.x * CGFloat(grid.cols) / size.width)
        guard row >= 0,row < grid.rows,col >= 0,let line = visibleRowsText(row..<(row+1)).first else{return}
        let regex = try? NSRegularExpression(pattern:#"(?<![\w:/])(?:\.?/?[\w.\-]+/)*[\w\-]+\.(?:swift|rs|py|js|jsx|ts|tsx|md|html?|css|json|toml|go|c|cpp|h|java|rb|sh|ya?ml|txt|png|jpe?g|pdf)\b"#,options:.caseInsensitive)
        for hit in regex?.matches(in:line,range:NSRange(line.startIndex...,in:line)) ?? [] where NSLocationInRange(col,hit.range) {
            openFile?((line as NSString).substring(with:hit.range))
        }
    }
    var onSPCKey: ((String) -> Bool)?
    private var attemptedMetal = false

    #if os(macOS)
    var onPasteAttachment: ((NSPasteboard) -> Bool)?
    var onTabShortcut: ((TerminalTabShortcut) -> Bool)?
    private var terminalShortcutMonitor: Any?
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
        if onPasteAttachment?(NSPasteboard.general) == true { return }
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

    static func isSPCShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.control, .shift, .option, .command])
        return modifiers == .control && (event.characters == "\u{04}" || event.charactersIgnoringModifiers?.lowercased() == "d")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let terminalShortcutMonitor {
            NSEvent.removeMonitor(terminalShortcutMonitor)
            self.terminalShortcutMonitor = nil
        }
        if let window {
            terminalShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      window.isKeyWindow, window.firstResponder === self, window.attachedSheet == nil else { return event }
                if Self.isSPCShortcut(event) {
                    if event.isARepeat || onSPCKey?("\u{04}") == true { return nil }
                } else if !event.modifierFlags.contains(.command) {
                    let key: String
                    switch event.keyCode {
                    case 123: key = "\u{1b}[D"
                    case 124: key = "\u{1b}[C"
                    case 125: key = "\u{1b}[B"
                    case 126: key = "\u{1b}[A"
                    default: key = event.characters ?? ""
                    }
                    if onSPCKey?(key) == true { return nil }
                }
                guard let shortcut = TerminalTabShortcut(event: event), onTabShortcut?(shortcut) == true else {
                    return event
                }
                return nil
            }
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
    var onPasteImage: ((UIImage) -> Void)?
    var onEndSelection: (() -> Void)?

    nonisolated override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        // SwiftTerm can clear the range on tap, resize or incoming output.
        // Read it on the main actor after SwiftTerm releases the terminal lock.
        Task { @MainActor [weak self] in
            guard let self, !self.allowMouseReporting, !self.selectionActive else { return }
            self.onEndSelection?()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = presses.filter { press in
            guard let key = press.key, !key.modifierFlags.contains(.command) else { return true }
            let input: String
            switch key.keyCode {
            case .keyboardD where key.modifierFlags.intersection([.control, .alternate, .shift]) == .control:
                input = "\u{04}"
            case .keyboardEscape: input = "\u{1b}"
            case .keyboardDeleteOrBackspace: input = "\u{7f}"
            case .keyboardReturnOrEnter: input = "\r"
            case .keyboardLeftArrow: input = "\u{1b}[D"
            case .keyboardRightArrow: input = "\u{1b}[C"
            case .keyboardDownArrow: input = "\u{1b}[B"
            case .keyboardUpArrow: input = "\u{1b}[A"
            default: input = key.characters
            }
            return onSPCKey?(input) != true
        }
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func insertText(_ text: String) {
        if onSPCKey?(text) == true { return }
        onEndSelection?()
        super.insertText(text)
    }

    override func deleteBackward() {
        if onSPCKey?("\u{7f}") == true { return }
        onEndSelection?()
        super.deleteBackward()
    }

    override func paste(_ sender: Any?) {
        onEndSelection?()
        if UIPasteboard.general.hasImages, let image = UIPasteboard.general.image, let onPasteImage {
            onPasteImage(image)
        } else {
            super.paste(sender)
        }
    }

    override func copy(_ sender: Any?) {
        if getSelection()?.isEmpty == false { super.copy(sender) }
        onEndSelection?()
    }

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

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MetalTerminalView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite else { return nil }
        let rows = nsView.terminalDimensions.rows
        guard rows > 0 else { return nil }
        // Use SwiftTerm's pixel-aligned row height so the footer follows the last drawable row.
        let rowHeight = nsView.getOptimalFrameSize().height / CGFloat(rows)
        guard rowHeight > 0 else { return nil }
        return CGSize(width: width, height: floor(height / rowHeight) * rowHeight)
    }
}
#else
struct TerminalSurface: UIViewRepresentable {
    let terminal: MetalTerminalView

    func makeUIView(context: Context) -> MetalTerminalView { terminal }
    func updateUIView(_ view: MetalTerminalView, context: Context) {}
}
#endif
