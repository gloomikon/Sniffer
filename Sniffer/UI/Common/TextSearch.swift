import AppKit
import Observation
import SwiftUI

/// Find-in-text for one `CodeTextView`: the query, the matches, and which one is current.
/// Not the system find bar: that one shares the query with other apps (and devices) through the find pasteboard.
@Observable
final class TextSearch {
    var query = "" {
        didSet { if query != oldValue { refresh(delay: .milliseconds(120)) } }
    }

    private(set) var count = 0
    /// Index of the current match, when there are any.
    private(set) var current = 0
    /// The matches shown belong to `query` (false while a new search runs).
    private(set) var isFresh = true
    /// Goes up when the search field should take the keyboard focus.
    private(set) var focusRequests = 0

    /// More matches than this are not highlighted or counted.
    nonisolated static let limit = 5_000

    @ObservationIgnored private var matches: [NSRange] = []
    @ObservationIgnored private weak var textView: NSTextView?
    @ObservationIgnored private var text = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    /// The search whose field has the keyboard focus.
    @ObservationIgnored static weak var fieldInUse: TextSearch?

    func focus() { focusRequests += 1 }

    /// Called by the text view when it appears and whenever its text is replaced.
    func attach(_ textView: NSTextView, text: String) {
        self.textView = textView
        self.text = text
        // The old ranges belong to the old text: drop them before anything can use them.
        matches = []
        guard !query.isEmpty else { return }
        // Never change observed state inside the SwiftUI update that calls this.
        task?.cancel()
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            self?.refresh(delay: nil)
        }
    }

    func next() { move(by: 1) }
    func previous() { move(by: -1) }

    private func move(by step: Int) {
        guard !matches.isEmpty else { return }
        let old = current
        current = (current + step + matches.count) % matches.count
        paint(matches[old], isCurrent: false)
        showCurrent()
    }

    private func refresh(delay: Duration?) {
        task?.cancel()
        let query = query
        guard !query.isEmpty else {
            show([])
            return
        }
        isFresh = false
        task = Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let text = self?.text else { return }
            let found = await Task.detached(priority: .userInitiated) { Self.ranges(of: query, in: text) }.value
            guard !Task.isCancelled else { return }
            self?.show(found)
        }
    }

    private func show(_ found: [NSRange]) {
        isFresh = true
        matches = found
        count = found.count
        current = 0
        if let textView, let layout = textView.layoutManager {
            let all = NSRange(location: 0, length: (textView.string as NSString).length)
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        }
        for range in found { paint(range, isCurrent: false) }
        showCurrent()
    }

    private func showCurrent() {
        guard matches.indices.contains(current), let textView else { return }
        let range = matches[current]
        paint(range, isCurrent: true)
        textView.scrollRangeToVisible(range)
    }

    /// Temporary attributes: the text storage (and its syntax colors) stays as it is.
    private func paint(_ range: NSRange, isCurrent: Bool) {
        guard let textView, let layout = textView.layoutManager,
              range.upperBound <= (textView.string as NSString).length else { return }
        // Black on both colors: syntax colors are hard to read on yellow.
        layout.addTemporaryAttributes([
            .backgroundColor: isCurrent ? NSColor.systemOrange : NSColor.systemYellow.withAlphaComponent(0.75),
            .foregroundColor: NSColor.black,
        ], forCharacterRange: range)
    }

    /// Case-insensitive, left to right, not overlapping.
    nonisolated static func ranges(of query: String, in text: String, limit: Int = limit) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let text = text as NSString
        var result: [NSRange] = []
        var start = 0
        while start < text.length, result.count < limit {
            let found = text.range(of: query, options: .caseInsensitive,
                                   range: NSRange(location: start, length: text.length - start))
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            start = found.upperBound
        }
        return result
    }
}

/// The search field above a text: query, "3 of 17", previous and next. Return goes to the next match,
/// Shift-Return to the previous one, Esc clears.
struct TextSearchField: View {
    @Bindable var search: TextSearch
    let prompt: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $search.query)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit {
                    if NSEvent.modifierFlags.contains(.shift) { search.previous() } else { search.next() }
                    focused = true
                }
                .onExitCommand { search.query = "" }
                .help("Press ⌘F in the text to search it")
            if !search.query.isEmpty {
                Text(status)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                button("chevron.up", "Previous match (⇧↩)", action: search.previous)
                    .disabled(search.count == 0)
                button("chevron.down", "Next match (↩)", action: search.next)
                    .disabled(search.count == 0)
                button("xmark.circle.fill", "Clear search") { search.query = "" }
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 6))
        .onChange(of: search.focusRequests) { focused = true }
        .onChange(of: focused) {
            if focused { TextSearch.fieldInUse = search } else if TextSearch.fieldInUse === search { TextSearch.fieldInUse = nil }
        }
        .onDisappear { if TextSearch.fieldInUse === search { TextSearch.fieldInUse = nil } }
    }

    private var status: String {
        guard search.count > 0 else { return search.isFresh ? "None" : "…" }
        return "\(search.current + 1) of \(search.count)\(search.count == TextSearch.limit ? "+" : "")"
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(label)
            .accessibilityLabel(label)
    }
}
