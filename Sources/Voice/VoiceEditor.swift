import SwiftUI

// Recreate the editor when returning from the terminal, keeping the selection and IME native.
#if os(iOS)
struct VoiceEditor: UIViewRepresentable {
    let voice: VoiceInput

    func makeCoordinator() -> Coordinator { Coordinator(voice) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .init(top: 12, left: 9, bottom: 8, right: 9)
        view.text = voice.text
        view.selectedRange = voice.selection
        view.delegate = context.coordinator
        view.accessibilityLabel = String(localized: "Voice Draft")
        let focus = voice.restoreFocus
        DispatchQueue.main.async { [weak view] in
            guard let view, view.window != nil else { return }
            if focus { view.becomeFirstResponder() }
            view.scrollRangeToVisible(view.selectedRange)
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}

    final class Coordinator: NSObject, UITextViewDelegate {
        let voice: VoiceInput
        init(_ voice: VoiceInput) { self.voice = voice }

        func textViewDidChange(_ textView: UITextView) {
            voice.text = textView.text
            voice.selection = textView.selectedRange
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard voice.phase == .editing else { return }
            voice.selection = textView.selectedRange
        }

        func textViewDidBeginEditing(_ textView: UITextView) { voice.restoreFocus = true }
    }
}
#else
struct VoiceEditor: NSViewRepresentable {
    let voice: VoiceInput

    func makeCoordinator() -> Coordinator { Coordinator(voice) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.font = .systemFont(ofSize: 16)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 9, height: 12)
        view.string = voice.text
        view.setSelectedRange(voice.selection)
        view.setAccessibilityLabel(String(localized: "Voice Draft"))
        view.delegate = context.coordinator
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window, window.isKeyWindow else { return }
            window.makeFirstResponder(view)
            view.scrollRangeToVisible(view.selectedRange())
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}

    final class Coordinator: NSObject, NSTextViewDelegate {
        let voice: VoiceInput
        init(_ voice: VoiceInput) { self.voice = voice }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            voice.text = view.string
            voice.selection = view.selectedRange()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard voice.phase == .editing, let view = notification.object as? NSTextView else { return }
            voice.selection = view.selectedRange()
        }
    }
}
#endif
