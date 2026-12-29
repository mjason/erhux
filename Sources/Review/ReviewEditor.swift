import Neon
import SwiftUI

#if os(macOS)
    typealias ReviewColor = NSColor
    typealias ReviewFont = NSFont
#else
    typealias ReviewColor = UIColor
    typealias ReviewFont = UIFont
#endif

#if os(macOS)
    final class CodeTextView: NSTextView {
        weak var gutter: ReviewGutter?

        override func mouseDown(with event: NSEvent) {
            gutter?.markLine(with: event)
            super.mouseDown(with: event)
        }
    }
    typealias CodeView = NSView
#else
    final class CodeTextView: UITextView {
        // The editor contains code, never attachments. Expose the text without
        // forcing accessibility to convert every syntax token into an AX run.
        override var accessibilityAttributedValue: NSAttributedString? {
            get {
                guard !isEditable else { return super.accessibilityAttributedValue }
                return NSAttributedString(string: text ?? "")
            }
            set { super.accessibilityAttributedValue = newValue }
        }
    }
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
    var showsNumbers = true
    var numberWidth: CGFloat {
        showsNumbers ? CGFloat(max(3, String(lines.starts.count).count)) * 8 + 18 : 0
    }
    var highlightedOffset: Int? {
        didSet { if oldValue != highlightedOffset { refresh() } }
    }

    #if os(macOS)
        override var isFlipped: Bool { true }
        @objc func refresh() { needsDisplay = true }
        override func mouseDown(with event: NSEvent) { markLine(with: event) }

        func markLine(with event: NSEvent) {
            guard editor?.isEditable == false, event.clickCount == 1 else { return }
            highlight(at: convert(event.locationInWindow, from: nil).y)
        }
    #else
        func refresh() { setNeedsDisplay() }
    #endif

    // Use the same viewport geometry for taps, line numbers and the full-width
    // background. A wrapped paragraph is one logical source line.
    private func visibleLines(_ visit: (NSRange, CGRect, CGFloat) -> Bool) {
        guard let editor, let layout = editor.textLayoutManager, let content = layout.textContentManager,
            let viewport = layout.textViewportLayoutController.viewportRange
        else { return }
        #if os(macOS)
            let origin = editor.textContainerOrigin.y - editor.visibleRect.minY
        #else
            let origin = editor.textContainerInset.top - editor.contentOffset.y
        #endif
        // Enumerate only fragments already laid out by the viewport controller.
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            let top = origin + fragment.layoutFragmentFrame.minY
            guard top < bounds.maxY else { return false }
            let range = fragment.rangeInElement
            guard !range.isEmpty, let first = fragment.textLineFragments.first else { return true }
            let start = content.offset(from: content.documentRange.location, to: range.location)
            let length = content.offset(from: range.location, to: range.endLocation)
            var height = fragment.layoutFragmentFrame.height
            if let last = fragment.textLineFragments.last, last.characterRange.length == 0 {
                height = last.typographicBounds.minY
            }
            let frame = CGRect(x: 0, y: top, width: bounds.width, height: height)
            return visit(NSRange(location: start, length: length), frame, top + first.typographicBounds.midY)
        }
    }

    func highlight(at y: CGFloat) {
        var offset: Int?
        visibleLines { range, frame, _ in
            if y >= frame.maxY { return true }
            if y >= frame.minY { offset = range.location }
            return false
        }
        highlightedOffset = offset
    }

    override func draw(_ rect: CGRect) {
        guard showsNumbers || highlightedOffset != nil else { return }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: ReviewFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        ]
        let width = numberWidth
        visibleLines { range, frame, center in
            let active = highlightedOffset.map { NSLocationInRange($0, range) } ?? false
            if active {
                ReviewColor(red: 0.55, green: 0.75, blue: 1, alpha: 0.12).setFill()
                #if os(macOS)
                    frame.fill()
                #else
                    UIRectFillUsingBlendMode(frame, .normal)
                #endif
            }
            guard showsNumbers else { return !active }
            let number = lines.number(at: range.location)
            guard number > 0, lines.starts[number - 1] == range.location else { return true }
            attrs[.foregroundColor] = ReviewColor(white: active ? 0.95 : 0.54, alpha: 1)
            let label = String(number) as NSString
            let size = label.size(withAttributes: attrs)
            let y = center - size.height / 2
            label.draw(at: CGPoint(x: width - size.width - 8, y: y.rounded()), withAttributes: attrs)
            return true
        }
    }
}

@MainActor
final class ReviewPane: CodeView {
    let editor = CodeTextView(usingTextLayoutManager: true)
    let gutter = ReviewGutter()
    private var pendingJump: NSRange?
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
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.textColor = ReviewColor(white: 0.89, alpha: 1)
        editor.isSelectable = true
        gutter.editor = editor
        gutter.showsNumbers = !diff
        addSubview(gutter)
        #if os(macOS)
            wantsLayer = true
            layer?.backgroundColor = background.cgColor
            editor.drawsBackground = false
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
            scroll.drawsBackground = false
            scroll.documentView = editor
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                gutter, selector: #selector(ReviewGutter.refresh),
                name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            addSubview(scroll)
            editor.gutter = gutter
        #else
            backgroundColor = background
            gutter.backgroundColor = .clear
            editor.backgroundColor = .clear
            editor.textContainerInset = UIEdgeInsets(top: 10, left: 4, bottom: 12, right: 4)
            editor.contentInsetAdjustmentBehavior = .never
            editor.autocorrectionType = .no
            editor.autocapitalizationType = .none
            editor.smartQuotesType = .no
            editor.smartDashesType = .no
            editor.smartInsertDeleteType = .no
            editor.spellCheckingType = .no
            editor.keyboardDismissMode = .interactive
            // Present one navigable document, including for long read-only files.
            editor.isAccessibilityElement = true
            addSubview(editor)
            let tap = UITapGestureRecognizer(target: self, action: #selector(markLine(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            addGestureRecognizer(tap)
        #endif
    }

    #if os(iOS)
        @objc private func markLine(_ tap: UITapGestureRecognizer) {
            if !editor.isEditable { gutter.highlight(at: tap.location(in: gutter).y) }
        }
    #endif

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
        let width = gutter.numberWidth
        gutter.frame = bounds
        let frame = CGRect(x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
        #if os(macOS)
            scroll.frame = frame
            editor.minSize = scroll.contentSize
        #else
            editor.frame = frame
        #endif
        applyJumpIfReady()
        gutter.refresh()
    }

    func index(_ text: String, change: NSTextStorage? = nil) {
        guard gutter.showsNumbers else { return }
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

    // Representables may receive their first navigation request before the
    // editor has a viewport. Scrolling then places the next line at the top.
    func jump(to range: NSRange) {
        pendingJump = range
        applyJumpIfReady()
    }

    private func applyJumpIfReady() {
        guard let range = pendingJump else { return }
        #if os(macOS)
            guard !scroll.bounds.isEmpty else { return }
        #else
            guard !editor.bounds.isEmpty else { return }
        #endif
        pendingJump = nil
        guard NSMaxRange(range) <= (storage?.length ?? 0) else { return }
        select(range, revealStart: true)
    }

    func select(_ range: NSRange, revealStart: Bool = false) {
        if !editor.isEditable { gutter.highlightedOffset = range.location }
        #if os(macOS)
            editor.setSelectedRange(range)
        #else
            editor.selectedRange = range
        #endif
        // A whole-line selection includes the newline. Reveal its start, not
        // the trailing insertion point (possibly in the next paragraph).
        let target = revealStart ? NSRange(location: range.location, length: min(1, range.length)) : range
        #if os(iOS)
            if revealStart { reveal(target) } else { editor.scrollRangeToVisible(range) }
        #else
            editor.scrollRangeToVisible(target)
        #endif
        gutter.refresh()
    }

    #if os(iOS)
        private func reveal(_ target: NSRange) {
            guard let layout = editor.textLayoutManager, let content = layout.textContentManager,
                let location = content.location(content.documentRange.location, offsetBy: target.location),
                let position = editor.position(from: editor.beginningOfDocument, offset: target.location)
            else {
                editor.scrollRangeToVisible(target)
                return
            }
            editor.layoutIfNeeded()
            // Offscreen fragment heights are estimates. Anchor TextKit at the
            // requested character before measuring, without laying out the whole file.
            let viewport = layout.textViewportLayoutController
            if viewport.viewportRange?.contains(location) != true {
                let anchor = viewport.relocateViewport(to: location)
                editor.setContentOffset(CGPoint(x: 0, y: max(0, anchor)), animated: false)
                editor.layoutIfNeeded()
            }
            let rect = editor.caretRect(for: position)
            let height = editor.bounds.height
            let margin = min(56, height / 4)
            if rect.minY < editor.bounds.minY + margin || rect.maxY > editor.bounds.maxY - margin {
                let bottom = max(0, editor.contentSize.height - height)
                let y = min(bottom, max(0, rect.midY - height * 0.4))
                editor.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            }
        }
    #endif
}

@MainActor
struct ReviewEditor {
    let store: ReviewStore
    let jump: NSRange?
    let jumpID: Int

    @MainActor final class Coordinator: NSObject {
        let store: ReviewStore
        var file: String
        let mode: ReviewMode
        let base: String
        let revision: UUID
        var applying = false
        let grammar = ReviewGrammar()
        var lastHighlight: ReviewHighlight?
        private var dirty: NSRange?
        var task: Task<Void, Never>?
        var lastJump = 0
        weak var pane: ReviewPane?

        init(_ store: ReviewStore) {
            self.store = store
            file = store.file
            mode = store.mode
            base = store.base
            revision = store.revision
        }

        // Undo and redo can mutate storage without a matching text-view delegate callback.
        @objc func storageChanged(_ notification: Notification) {
            guard let storage = notification.object as? NSTextStorage,
                storage.editedMask.contains(.editedCharacters)
            else { return }
            // Coalesce edits between keystrokes, in the latest UTF-16 coordinates.
            let edit = storage.editedRange
            let start = min(edit.location, dirty?.location ?? edit.location)
            let end = max(NSMaxRange(edit), (dirty.map(NSMaxRange) ?? 0) + storage.changeInLength)
            dirty = NSRange(location: start, length: end - start)
            changed(storage)
        }

        func changed(_ change: NSTextStorage? = nil) {
            guard !applying, revision == store.revision, store.editing, let pane, let storage = pane.storage else { return }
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
                let provider = ReviewSyntax.provider(
                    text, file: store.file, grammar: grammar, previous: lastHighlight)
                let app = await provider.async(dirty ?? NSRange(location: 0, length: storage.length))
                guard !Task.isCancelled, !pane.composing, storage.string == text, store.editing,
                    let range = app.range, NSMaxRange(range) <= storage.length
                else { return }
                lastHighlight = ReviewHighlight(length: storage.length, tokens: app.tokens)
                dirty = nil
                applying = true
                storage.beginEditing()
                defer {
                    storage.endEditing()
                    applying = false
                    pane.gutter.refresh()
                }
                storage.addAttribute(.foregroundColor, value: ReviewColor(white: 0.89, alpha: 1), range: range)
                for token in app.tokens where NSIntersectionRange(token.range, range).length > 0 {
                    if let color = ReviewSyntax.color(for: token) {
                        storage.addAttribute(
                            .foregroundColor, value: color, range: NSIntersectionRange(token.range, range))
                    }
                }
            }
        }

        func stop() {
            task?.cancel()
            if let pane, store.base == base, store.tabs.contains(ReviewTab(file)) {
                store.positions[file, default: [:]][mode] = ReviewStore.Position(
                    y: pane.scrollY, highlight: pane.gutter.highlightedOffset,
                    selection: pane.selection)
            }
            NotificationCenter.default.removeObserver(
                self, name: NSTextStorage.didProcessEditingNotification, object: pane?.storage)
            pane?.editor.delegate = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(store) }

    func makePane(_ c: Coordinator) -> ReviewPane {
        let diff = store.mode == .diff ? store.diff : nil
        let pane = ReviewPane(diff: diff != nil)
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
        store.capturePosition = { [weak pane] in
            guard let pane else { return nil }
            return ReviewStore.Position(y: pane.scrollY, highlight: pane.gutter.highlightedOffset, selection: pane.selection)
        }
        pane.index(text)
        let file = store.file
        c.task = Task { [weak pane, weak c] in
            await Task.yield()
            guard !Task.isCancelled, let pane, let c else { return }
            if let position = store.positions[c.file]?[c.mode], c.lastJump == 0 {
                let length = pane.storage?.length ?? 0
                if let range = position.selection, (pane.editor.isEditable || range.length > 0),
                   range.location >= 0, range.location <= length, range.length >= 0,
                   range.length <= length - range.location {
                    pane.select(range)
                } else if !pane.editor.isEditable, let offset = position.highlight, offset >= 0, offset < length {
                    pane.gutter.highlightedOffset = offset
                }
                pane.restore(position.y)
            }
            guard text.utf16.count < 300_000 else { return }
            let provider = ReviewSyntax.provider(text, file: file, diff: diff, grammar: c.grammar)
            let app = await provider.async(NSRange(location: 0, length: text.utf16.count))
            guard !Task.isCancelled else { return }
            let styled = await ReviewSyntax.style(text, app: app, diff: diff)
            guard !Task.isCancelled, !pane.composing, let storage = pane.storage, storage.string == text else {
                return
            }
            // Change attributes only. Replacing the text here would reset selection and undo.
            c.lastHighlight = ReviewHighlight(length: storage.length, tokens: app.tokens)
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
        // A move can preserve the live text view and its undo history.
        if c.revision == store.revision, c.file != store.file, store.editing {
            c.file = store.file
            c.lastHighlight = nil
            c.changed()
        }
        let editable = store.editing && !store.saving
        if pane.editor.isEditable != editable {
            pane.editor.isEditable = editable
            pane.gutter.highlightedOffset = nil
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
            pane.jump(to: jump)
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
    extension ReviewPane: UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }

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
