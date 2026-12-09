import AppKit
import SwiftUI

/// Monospaced NSTextView: fast with large text (SwiftUI `Text` is not), editable for scripts and bodies.
struct CodeTextView: NSViewRepresentable {
    @Binding var text: String
    var isEditable = false
    var wrapsLines = true
    var accessibilityLabel: String = "Text"
    /// Syntax coloring; nil keeps the text plain.
    var language: SyntaxLanguage?
    /// Highlights what the search field looks for; nil when the view has no search field.
    var search: TextSearch?

    init(text: Binding<String>, isEditable: Bool = true, wrapsLines: Bool = true, language: SyntaxLanguage? = nil,
         accessibilityLabel: String = "Text") {
        _text = text
        self.isEditable = isEditable
        self.wrapsLines = wrapsLines
        self.language = language
        self.accessibilityLabel = accessibilityLabel
    }

    /// Read-only.
    init(_ text: String, wrapsLines: Bool = true, language: SyntaxLanguage? = nil, search: TextSearch? = nil,
         accessibilityLabel: String = "Text") {
        self.search = search
        _text = .constant(text)
        self.isEditable = false
        self.wrapsLines = wrapsLines
        self.language = language
        self.accessibilityLabel = accessibilityLabel
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        // TextKit 1 to read: TextKit 2 guesses the height of lines it hasn't laid out, so long texts jump while
        // scrolling. Editors keep TextKit 2, where typing in a large text is about twice as fast.
        let textView = LocalCopyTextView(usingTextLayoutManager: isEditable)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize - 1, weight: .regular)
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.setAccessibilityLabel(accessibilityLabel)
        applyWrapping(to: textView, in: scrollView)
        context.coordinator.language = language
        textView.typingAttributes[.foregroundColor] = NSColor.labelColor
        textView.string = text
        context.coordinator.shown = text
        context.coordinator.highlight(textView)
        textView.search = search
        search?.attach(textView, text: text)
        textView.isEditable = isEditable
        textView.isSelectable = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        textView.isEditable = isEditable
        let languageChanged = context.coordinator.language != language
        context.coordinator.language = language
        if context.coordinator.shown != text {
            let selection = textView.selectedRanges
            textView.typingAttributes[.foregroundColor] = NSColor.labelColor
            textView.string = text
            context.coordinator.shown = text
            context.coordinator.highlight(textView)
            if isEditable {
                let length = (text as NSString).length
                textView.selectedRanges = selection.filter { $0.rangeValue.upperBound <= length }
            } else {
                textView.scroll(.zero)
            }
            search?.attach(textView, text: text)
        } else if languageChanged {
            context.coordinator.highlight(textView)
        }
    }

    private func applyWrapping(to textView: NSTextView, in scrollView: NSScrollView) {
        guard !wrapsLines, let container = textView.textContainer else { return }
        scrollView.hasHorizontalScroller = true
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        container.widthTracksTextView = false
        container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        /// The text last put into (or typed into) the view. Comparing against it is O(1) when unchanged
        /// (same string storage); reading `textView.string` would copy and compare megabytes on every update.
        var shown = ""
        var language: SyntaxLanguage?

        init(text: Binding<String>) {
            self.text = text
        }

        func highlight(_ textView: NSTextView) {
            // Typed (and assigned) text takes its color from typingAttributes: keep that neutral.
            textView.typingAttributes[.foregroundColor] = NSColor.labelColor
            guard let storage = textView.textStorage else { return }
            SyntaxHighlighter.apply(language, to: storage)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            shown = textView.string
            text.wrappedValue = shown
            // Re-color while typing; editors hold scripts and hand-written bodies, small enough for a full pass.
            if textView.textStorage.map({ $0.length <= 200_000 }) ?? false {
                highlight(textView)
            } else {
                textView.typingAttributes[.foregroundColor] = NSColor.labelColor
            }
        }
    }
}

/// Cmd-C puts the selection on this Mac's pasteboard only (captured tokens must not reach Universal Clipboard).
final class LocalCopyTextView: NSTextView {
    /// The search field that belongs to this text (Cmd-F goes there).
    weak var search: TextSearch?

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0 else { return }
        Pasteboard.copy((string as NSString).substring(with: range))
    }
}

/// Copies plain text to the general pasteboard.
enum Pasteboard {
    static func copy(_ text: String) {
        let board = NSPasteboard.general
        // Local only: captured tokens must not sync to other devices through Universal Clipboard.
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(text, forType: .string)
    }
}

/// A small capsule label: rule kinds, the agent badge, rule names in the traffic table.
struct Badge: View {
    let text: String
    var color: Color = .accentColor

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: .capsule)
    }
}
