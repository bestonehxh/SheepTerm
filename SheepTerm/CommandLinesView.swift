import AppKit
import SwiftUI

/// The box commands are typed in (Broadcast, Edit Snippets): plain text
/// exactly as typed (6.1 (52)). SwiftUI's
/// `TextEditor` is an NSTextView with the system's substitutions ON — it
/// turned `"uplink"` into curly quotes and `--force` into a dash on the way
/// to every ticked device — and it kept Esc for itself.
struct CommandLinesView: NSViewRepresentable {
    @Binding var text: String
    /// Whose commands these are (a snippet's id): ⌘Z never crosses from one
    /// to the next, also when both hold the same text.
    var owner: UUID?
    /// Broadcast opens on the box; Edit Snippets opens on its list.
    var takesFocus = true
    /// Bumped when the terminal's theme or font changes.
    var look = 0
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        Self.paint(textView)
        textView.textContainerInset = NSSize(width: 4, height: 7)
        textView.textContainer?.lineFragmentPadding = 5
        Self.makePlain(textView)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        scroll.documentView = textView
        context.coordinator.textView = textView
        guard takesFocus else { return scroll }
        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            window.makeFirstResponder(textView)
        }
        return scroll
    }

    /// The terminal's own font and colours: these lines are going there. For
    /// the text, what is typed next and the caret; the text itself, the
    /// selection and ⌘Z are not touched.
    static func paint(_ textView: NSTextView) {
        textView.font = CommandBox.font
        textView.textColor = CommandBox.ink
        textView.insertionPointColor = CommandBox.ink
        textView.typingAttributes[.font] = CommandBox.font
        textView.typingAttributes[.foregroundColor] = CommandBox.ink
    }

    /// Nothing between the keys and the device: no curly quotes, dashes,
    /// replacements, corrections, links or completions.
    static func makePlain(_ textView: NSTextView) {
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let changedOwner = coordinator.parent.owner != owner
        let changedLook = coordinator.parent.look != look
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if changedLook { Self.paint(textView) }
        let changedText = textView.string != text
        if changedText { textView.string = text }
        // Another snippet, or text put in by a button: ⌘Z must not play the
        // old text's edits into this one.
        if changedOwner || changedText {
            textView.breakUndoCoalescing()
            coordinator.undo.removeAllActions()
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommandLinesView
        weak var textView: NSTextView?
        /// The box's own, not the window's.
        let undo = UndoManager()

        init(_ parent: CommandLinesView) {
            self.parent = parent
            super.init()
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undone), name: name, object: undo)
            }
        }

        /// Text ⌘Z brings back has the colours it was deleted in, and the text
        /// view does not always report it as a change.
        @objc private func undone() {
            guard let textView else { return }
            CommandLinesView.paint(textView)
            if parent.text != textView.string { parent.text = textView.string }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
        }

        /// Text an input method is still composing is no change to the text
        /// view yet. It is in the box, so it is what is sent and saved — and
        /// the next redraw must not find an older text and put that back.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, textView.hasMarkedText(), parent.text != textView.string else { return }
            parent.text = textView.string
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        /// Esc closes the sheet (the text view would open completions), and
        /// Tab goes on to the next field: a Tab typed here cannot be seen,
        /// and a device takes it as a request to complete the word. ⌥Tab
        /// still types one.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            case #selector(NSResponder.insertTab(_:)): textView.window?.selectKeyView(following: textView)
            case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectKeyView(preceding: textView)
            default: return false
            }
            return true
        }
    }
}

/// `CommandLinesView` as a small terminal: the colours and font of the user's
/// terminal in a card like a split pane's, with the greyed example while empty.
struct CommandBox: View {
    @Binding var text: String
    var owner: UUID?
    let example: String
    var takesFocus = true
    let onCancel: () -> Void

    @State private var look = 0

    static var font: NSFont { NSFont(descriptor: Theme.terminalFont.fontDescriptor, size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular) }
    static var ink: NSColor { Theme.nsColor(Theme.currentTerminalTheme.foreground) }

    var body: some View {
        let card = RoundedRectangle(cornerRadius: PaneVeil.D3.cornerRadius, style: .continuous)
        ZStack(alignment: .topLeading) {
            CommandLinesView(text: $text, owner: owner, takesFocus: takesFocus, look: look, onCancel: onCancel)
            if text.isEmpty {
                Text(verbatim: example)
                    .font(Font(Self.font))
                    .foregroundStyle(Color(nsColor: Self.ink).opacity(0.35))
                    .padding(.leading, 9)
                    .padding(.top, 7)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.termBackground, in: card)
        .clipShape(card)
        .overlay(card.strokeBorder(Theme.ink.opacity(0.14), lineWidth: PaneVeil.D3.border))
        .onReceive(NotificationCenter.default.publisher(for: Theme.terminalThemeDidChange)) { _ in look += 1 }
    }
}
