import Neon
import SwiftTreeSitter
import SwiftUI
import TreeSitterSwift

#if os(macOS)
    typealias ReviewColor = NSColor
    typealias ReviewFont = NSFont
#else
    typealias ReviewColor = UIColor
    typealias ReviewFont = UIFont
#endif

enum ReviewSyntax {
    static func tokens(_ text: String, swift: Bool) -> TokenApplication {
        let range = NSRange(location: 0, length: text.utf16.count)
        guard range.length < 300_000 else { return .noChange }
        var tokens = [Token]()
        if swift, let url = Bundle.main.url(forResource: "SwiftReview", withExtension: "scm"),
            let data = try? Data(contentsOf: url)
        {
            let language = Language(tree_sitter_swift())
            let parser = Parser()
            if (try? parser.setLanguage(language)) != nil, let tree = parser.parse(text),
                let query = try? Query(language: language, data: data)
            {
                let cursor = query.execute(in: tree)
                while let capture = cursor.nextCapture() {
                    if Task.isCancelled { return .noChange }
                    if let name = capture.name { tokens.append(Token(name: name, range: capture.range)) }
                }
                return TokenApplication(tokens: tokens, range: range)
            }
        }
        let pattern =
            #"(//[^\n]*|/\*[\s\S]*?\*/|#[^\n]*)|("(?:\\.|[^"\\])*"|'[^'\n]*')|\b(import|if|else|do|while|struct|class|return|def|async|fn|function|public|private|let|const|var|new|for|in|try|await|case|enum|func|guard|override|mut|pub|use|impl|true|false|null|nil|throws|type|interface|export)\b|\b([A-Z]\w*|\d+)\b"#
        let names = ["", "comment", "string", "keyword", "type"]
        if let regex = try? NSRegularExpression(pattern: pattern) {
            regex.enumerateMatches(in: text, range: range) { match, _, stop in
                if Task.isCancelled {
                    stop.pointee = true
                    return
                }
                guard let match else { return }
                for i in 1..<match.numberOfRanges where match.range(at: i).location != NSNotFound {
                    tokens.append(Token(name: names[i], range: match.range))
                }
            }
        }
        return TokenApplication(tokens: tokens, range: range)
    }

    static func color(for token: Token) -> ReviewColor? {
        let color: ReviewColor
        switch token.name.split(separator: ".").first {
        case "type", "number", "constant", "constructor": color = .systemTeal
        case "keyword", "conditional", "repeat", "include", "exception", "modifier":
            color = .systemPink
        case "string", "character": color = .systemOrange
        case "comment": color = .systemGray
        case "function", "method": color = ReviewColor(red: 0.68, green: 0.62, blue: 1, alpha: 1)
        default: return nil
        }
        return color
    }

    // Small edits are styled synchronously. A full file parse never runs on the main actor.
    static func provider(_ text: String, swift: Bool) -> TokenProvider {
        TokenProvider(
            syncValue: { range in
                guard range.length < 2048, !swift else { return nil }
                let line = (text as NSString).substring(with: range)
                return TokenApplication(
                    tokens: tokens(line, swift: false).tokens.map {
                        Token(
                            name: $0.name,
                            range: NSRange(location: range.location + $0.range.location, length: $0.range.length))
                    }, range: range)
            },
            asyncValue: { _, range in
                await parse(text, swift: swift, range: range)
            })
    }

    static func parse(_ text: String, swift: Bool, range: NSRange) async -> TokenApplication {
        let all = tokens(text, swift: swift)
        return TokenApplication(
            tokens: all.tokens.filter { NSIntersectionRange($0.range, range).length > 0 }, range: range)
    }

    static func style(_ text: String, app: TokenApplication, diff: Bool) async -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let content = NSMutableAttributedString(
            string: text,
            attributes: [
                .paragraphStyle: paragraph,
                .font: ReviewFont.monospacedSystemFont(ofSize: 14, weight: .regular),
                .foregroundColor: ReviewColor(white: 0.89, alpha: 1),
            ])
        for token in app.tokens {
            guard let color = color(for: token) else { continue }
            if NSMaxRange(token.range) <= content.length {
                content.addAttribute(.foregroundColor, value: color, range: token.range)
            }
        }
        if diff {
            let raw = text as NSString
            var i = 0
            while i < raw.length && !Task.isCancelled {
                let line = raw.lineRange(for: NSRange(location: i, length: 0))
                let color: ReviewColor?
                let marker = raw.character(at: i) == 64 || line.length < 13 ? i : i + 11
                if marker != i {
                    content.addAttribute(
                        .foregroundColor, value: ReviewColor.systemGray, range: NSRange(location: i, length: 11)
                    )
                }
                switch raw.character(at: marker) {
                case 43: color = .systemGreen
                case 45: color = .systemRed
                case 64: color = .systemBlue
                default: color = nil
                }
                if let color {
                    content.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.19), range: line)
                    content.addAttribute(
                        .foregroundColor, value: color, range: NSRange(location: marker, length: 1))
                }
                i = NSMaxRange(line)
            }
        }
        return content
    }
}

#if os(macOS)
    typealias CodeTextView = NSTextView
    typealias CodeView = NSView
#else
    typealias CodeTextView = UITextView
    typealias CodeView = UIView
#endif

// TextKit locations are UTF-16 offsets. Number logical lines, not visual wraps.
struct ReviewLineIndex {
    private(set) var starts = [0]

    init(_ text: String) {
        let string = text as NSString
        var offset = 0
        while offset < string.length {
            string.getLineStart(nil, end: &offset, contentsEnd: nil, for: NSRange(location: offset, length: 0))
            if offset < string.length || [10, 13, 0x2028, 0x2029].contains(string.character(at: offset - 1)) {
                starts.append(offset)
            }
        }
    }

    // Re-scan the affected lines and their neighbours so CRLF joins and splits
    // are accounted for without walking every character after each keystroke.
    mutating func replace(in text: NSString, edited: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(edited) - delta
        let lower = max(0, number(at: edited.location) - 2)
        let upper = min(starts.count, number(at: oldEnd) + 1)
        let from = starts[lower]
        let end = upper == starts.count ? text.length : starts[upper] + delta
        let section = text.substring(with: NSRange(location: from, length: end - from))
        var replacement = ReviewLineIndex(section).starts.map { from + $0 }
        if upper < starts.count {
            if replacement.last == end { replacement.removeLast() }
            if delta != 0 {
                for i in upper..<starts.count { starts[i] += delta }
            }
        }
        starts.replaceSubrange(lower..<upper, with: replacement)
    }

    func number(at offset: Int) -> Int {
        var low = 0
        var high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

@MainActor
final class ReviewGutter: CodeView {
    weak var editor: CodeTextView?
    var lines = ReviewLineIndex("")

    #if os(macOS)
        override var isFlipped: Bool { true }
        @objc func refresh() { needsDisplay = true }
    #else
        func refresh() { setNeedsDisplay() }
    #endif

    override func draw(_ rect: CGRect) {
        guard let editor, let layout = editor.textLayoutManager, let content = layout.textContentManager,
            let viewport = layout.textViewportLayoutController.viewportRange
        else { return }
        #if os(macOS)
            let origin = editor.textContainerOrigin.y - editor.visibleRect.minY
        #else
            let origin = editor.textContainerInset.top - editor.contentOffset.y
        #endif
        let attrs: [NSAttributedString.Key: Any] = [
            .font: ReviewFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: ReviewColor(white: 0.54, alpha: 1),
        ]
        // Enumerate only fragments already laid out by the viewport controller.
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            let top = origin + fragment.layoutFragmentFrame.minY
            guard top < bounds.maxY else { return false }
            guard let first = fragment.textLineFragments.first else { return true }
            let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            let number = lines.number(at: start)
            guard number > 0, lines.starts[number - 1] == start else { return true }
            let label = String(number) as NSString
            let size = label.size(withAttributes: attrs)
            let y = top + first.typographicBounds.midY - size.height / 2
            label.draw(at: CGPoint(x: bounds.width - size.width - 8, y: y.rounded()), withAttributes: attrs)
            return true
        }
    }
}

@MainActor
final class ReviewPane: CodeView {
    let editor = CodeTextView(usingTextLayoutManager: true)
    let gutter = ReviewGutter()
    #if os(macOS)
        let scroll = NSScrollView()
    #endif

    var storage: NSTextStorage? {
        (editor.textLayoutManager?.textContentManager as? NSTextContentStorage)?.textStorage
    }
    var selection: NSRange {
        #if os(macOS)
            editor.selectedRange()
        #else
            editor.selectedRange
        #endif
    }
    var composing: Bool {
        #if os(macOS)
            editor.hasMarkedText()
        #else
            editor.markedTextRange != nil
        #endif
    }
    var scrollY: CGFloat {
        #if os(macOS)
            scroll.contentView.bounds.minY
        #else
            editor.contentOffset.y
        #endif
    }

    init(diff: Bool) {
        super.init(frame: .zero)
        let background = ReviewColor(white: 0.075, alpha: 1)
        editor.backgroundColor = background
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.textColor = ReviewColor(white: 0.89, alpha: 1)
        editor.isSelectable = true
        gutter.editor = editor
        gutter.isHidden = diff
        #if os(macOS)
            wantsLayer = true
            layer?.backgroundColor = background.cgColor
            editor.isRichText = false
            editor.allowsUndo = true
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isContinuousSpellCheckingEnabled = false
            editor.isAutomaticLinkDetectionEnabled = false
            editor.isAutomaticDataDetectionEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.textContainerInset = NSSize(width: 4, height: 10)
            editor.isHorizontallyResizable = true
            editor.isVerticallyResizable = true
            editor.maxSize = NSSize(width: 10_000_000, height: CGFloat.greatestFiniteMagnitude)
            editor.textContainer?.widthTracksTextView = false
            editor.textContainer?.containerSize = editor.maxSize
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.backgroundColor = background
            scroll.documentView = editor
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                gutter, selector: #selector(ReviewGutter.refresh),
                name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            addSubview(scroll)
        #else
            backgroundColor = background
            gutter.backgroundColor = background
            editor.textContainerInset = UIEdgeInsets(top: 10, left: 4, bottom: 12, right: 4)
            editor.contentInsetAdjustmentBehavior = .never
            editor.autocorrectionType = .no
            editor.autocapitalizationType = .none
            editor.smartQuotesType = .no
            editor.smartDashesType = .no
            editor.smartInsertDeleteType = .no
            editor.spellCheckingType = .no
            editor.keyboardDismissMode = .interactive
            addSubview(editor)
        #endif
        addSubview(gutter)
    }

    required init?(coder: NSCoder) { fatalError("Use init(diff:)") }

    #if os(macOS)
        override func layout() {
            super.layout()
            arrange()
        }
    #else
        override func layoutSubviews() {
            super.layoutSubviews()
            arrange()
        }
    #endif

    private func arrange() {
        let width: CGFloat =
            gutter.isHidden ? 0 : CGFloat(max(3, String(gutter.lines.starts.count).count)) * 8 + 18
        gutter.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        let frame = CGRect(x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
        #if os(macOS)
            scroll.frame = frame
            editor.minSize = scroll.contentSize
        #else
            editor.frame = frame
        #endif
        gutter.refresh()
    }

    func index(_ text: String, change: NSTextStorage? = nil) {
        guard !gutter.isHidden else { return }
        if let change {
            gutter.lines.replace(in: text as NSString, edited: change.editedRange, delta: change.changeInLength)
        } else {
            gutter.lines = ReviewLineIndex(text)
        }
        #if os(macOS)
            needsLayout = true
        #else
            setNeedsLayout()
        #endif
        gutter.refresh()
    }

    func restore(_ offset: CGFloat) {
        #if os(macOS)
            layoutSubtreeIfNeeded()
            editor.scroll(NSPoint(x: 0, y: offset))
        #else
            layoutIfNeeded()
            editor.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        #endif
        gutter.refresh()
    }

    func select(_ range: NSRange) {
        #if os(macOS)
            editor.setSelectedRange(range)
        #else
            editor.selectedRange = range
        #endif
        editor.scrollRangeToVisible(range)
        gutter.refresh()
    }
}

@MainActor
struct ReviewEditor {
    let store: ReviewStore
    let jump: NSRange?
    let jumpID: Int

    @MainActor final class Coordinator: NSObject {
        let store: ReviewStore
        let key: String
        var applying = false
        var task: Task<Void, Never>?
        var lastJump = 0
        weak var pane: ReviewPane?

        init(_ store: ReviewStore) {
            self.store = store
            key = store.base + store.mode.rawValue + store.file
        }

        // Undo and redo can mutate storage without a matching text-view delegate callback.
        @objc func storageChanged(_ notification: Notification) {
            guard let storage = notification.object as? NSTextStorage,
                storage.editedMask.contains(.editedCharacters)
            else { return }
            changed(storage)
        }

        func changed(_ change: NSTextStorage? = nil) {
            guard !applying, store.editing, let pane, let storage = pane.storage else { return }
            task?.cancel()
            let text = storage.string
            if change != nil || store.draft != text {
                store.draft = text
                pane.index(text, change: change)
            }
            guard !pane.composing, storage.length < 300_000 else { return }
            task = Task { [weak self, weak pane] in
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                guard let self, let pane, !pane.composing, storage.string == text else { return }
                let range = (text as NSString).lineRange(
                    for: NSRange(location: min(pane.selection.location, storage.length), length: 0))
                guard range.length > 0, range.length < 4096 else { return }
                let provider = ReviewSyntax.provider(text, swift: store.ext == "swift")
                let app: TokenApplication
                if let instant = provider.sync(range) { app = instant } else { app = await provider.async(range) }
                guard !Task.isCancelled, !pane.composing, storage.string == text, store.editing else { return }
                applying = true
                storage.beginEditing()
                defer {
                    storage.endEditing()
                    applying = false
                    pane.gutter.refresh()
                }
                storage.addAttribute(.foregroundColor, value: ReviewColor(white: 0.89, alpha: 1), range: range)
                for token in app.tokens {
                    if let color = ReviewSyntax.color(for: token) {
                        storage.addAttribute(
                            .foregroundColor, value: color, range: NSIntersectionRange(token.range, range))
                    }
                }
            }
        }

        func stop() {
            task?.cancel()
            store.offsets[key] = pane?.scrollY
            NotificationCenter.default.removeObserver(
                self, name: NSTextStorage.didProcessEditingNotification, object: pane?.storage)
            pane?.editor.delegate = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(store) }

    func makePane(_ c: Coordinator) -> ReviewPane {
        let diff = store.mode == .diff
        let pane = ReviewPane(diff: diff)
        c.pane = pane
        pane.editor.isEditable = store.editing
        let text = store.editing ? store.draft : store.source
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let attributes: [NSAttributedString.Key: Any] = [
            .font: ReviewFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: ReviewColor(white: 0.89, alpha: 1), .paragraphStyle: style,
        ]
        pane.storage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        pane.editor.typingAttributes = attributes
        pane.editor.delegate = c
        if let storage = pane.storage {
            NotificationCenter.default.addObserver(
                c, selector: #selector(Coordinator.storageChanged(_:)),
                name: NSTextStorage.didProcessEditingNotification, object: storage)
        }
        pane.index(text)
        let ext = store.ext
        c.task = Task { [weak pane, weak c] in
            await Task.yield()
            guard !Task.isCancelled, let pane, let c else { return }
            if let y = store.offsets[c.key], c.lastJump == 0 { pane.restore(y) }
            guard text.utf16.count < 300_000 else { return }
            let provider = ReviewSyntax.provider(text, swift: ext == "swift" && !diff)
            let app = await provider.async(NSRange(location: 0, length: text.utf16.count))
            guard !Task.isCancelled else { return }
            let styled = await ReviewSyntax.style(text, app: app, diff: diff)
            guard !Task.isCancelled, !pane.composing, let storage = pane.storage, storage.string == text else {
                return
            }
            // Change attributes only. Replacing the text here would reset selection and undo.
            c.applying = true
            storage.beginEditing()
            styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
                storage.setAttributes(attributes, range: range)
            }
            storage.endEditing()
            c.applying = false
            pane.gutter.refresh()
        }
        return pane
    }

    func update(_ pane: ReviewPane, _ c: Coordinator) {
        let editable = store.editing && !store.saving
        if pane.editor.isEditable != editable {
            pane.editor.isEditable = editable
            if editable {
                #if os(macOS)
                    pane.window?.makeFirstResponder(pane.editor)
                #else
                    pane.editor.becomeFirstResponder()
                #endif
            }
        }
        if c.lastJump != jumpID, let jump, NSMaxRange(jump) <= (pane.storage?.length ?? 0) {
            c.lastJump = jumpID
            pane.select(jump)
        }
    }
}

#if os(macOS)
    extension ReviewEditor.Coordinator: NSTextViewDelegate {
        func textDidChange(_ notification: Notification) { changed() }
    }
    extension ReviewEditor: NSViewRepresentable {
        func makeNSView(context: Context) -> ReviewPane { makePane(context.coordinator) }
        func updateNSView(_ view: ReviewPane, context: Context) { update(view, context.coordinator) }
        static func dismantleNSView(_ view: ReviewPane, coordinator: Coordinator) { coordinator.stop() }
    }
#else
    extension ReviewEditor.Coordinator: UITextViewDelegate {
        func textViewDidChange(_ textView: UITextView) { changed() }
        func scrollViewDidScroll(_ scrollView: UIScrollView) { pane?.gutter.refresh() }
    }
    extension ReviewEditor: UIViewRepresentable {
        func makeUIView(context: Context) -> ReviewPane { makePane(context.coordinator) }
        func updateUIView(_ view: ReviewPane, context: Context) { update(view, context.coordinator) }
        static func dismantleUIView(_ view: ReviewPane, coordinator: Coordinator) { coordinator.stop() }
    }
#endif
