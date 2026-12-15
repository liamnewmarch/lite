import AppKit
import TermCore

/// Find in scrollback (Edit › Find, Cmd-F): a small Liquid Glass panel at the top right of the
/// tab, over the terminal, with a search field and a match count ("3 of 27").
///
/// Searching is the engine's (`TerminalEngine.find`, SwiftTerm's search code through the bridge);
/// the view keeps the query and the current match (`TerminalView.find`) and draws the matches on
/// screen each frame (`GridSnapshot.findHighlights`). Like Terminal.app, typing selects the first
/// match from the top of the scrollback; Return / Cmd-G go down to newer output, Shift-Return /
/// Shift-Cmd-G up, wrapping.
/// Esc closes it; the view stays where the match was. Plain text, smart case (`FindQuery`).
@MainActor
final class FindBar: NSView, NSTextFieldDelegate {
    /// The text changed (typing, paste, Use Selection for Find).
    var onChange: ((String) -> Void)?
    /// Return / Shift-Return (also ↑ / ↓).
    var onStep: ((FindDirection) -> Void)?
    /// Esc.
    var onClose: (() -> Void)?

    private static let width: CGFloat = 300
    private static let height: CGFloat = 36

    private let glass = NSGlassEffectView()
    private let field = NSTextField()
    private let count = NSTextField(labelWithString: "")

    init(text: String) {
        super.init(frame: .zero)
        glass.style = .regular
        glass.cornerRadius = Self.height / 2
        let content = NSView()
        glass.contentView = content
        addSubview(glass)

        field.placeholderString = "Find"
        field.stringValue = text
        field.font = .systemFont(ofSize: 14)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.cell?.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        content.addSubview(field)

        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        content.addSubview(count)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var text: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    /// Focuses the field with its text selected, so typing replaces it (Cmd-F again does this).
    func focus() {
        window?.makeFirstResponder(field)
        TextFieldEditing.prepare(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Text editing keys (Cmd-A, Cmd-Left, Cmd-Z…) go to the field, not the menus or bindings.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        TextFieldEditing.performKeyEquivalent(event, in: field) || super.performKeyEquivalent(with: event)
    }

    /// Whether the field has the keys (rather than the terminal).
    var isEditing: Bool { field.currentEditor() != nil && window?.firstResponder === field.currentEditor() }

    /// Text typed into the field from outside (the control interface's `send-text`).
    func insert(_ text: String) {
        if !isEditing {
            window?.makeFirstResponder(field)
            TextFieldEditing.prepare(field)
        }
        field.currentEditor()?.insertText(text)
    }

    /// "3 of 27", "No matches", or nothing while the field is empty. The query keeps its colour
    /// either way (red for no matches was tried; the owner didn't like it).
    func show(_ summary: FindSummary) {
        count.stringValue = text.isEmpty ? "" : summary.label
        needsLayout = true
    }

    // MARK: - Layout

    /// Top right of `view`, below its title/tab bar. Call after adding it to `view`, and again
    /// when the view's geometry changes.
    func place(in view: TerminalView) {
        let width = max(120, min(Self.width, view.bounds.width - 24))
        let top = view.bounds.maxY - view.topInset - 12
        frame = NSRect(x: (view.bounds.width - width - 12).rounded(), y: (top - Self.height).rounded(),
                       width: width, height: Self.height)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let (w, h) = (bounds.width, bounds.height)
        glass.frame = bounds
        // The label's cell adds padding to the text; intrinsicContentSize left "1 of 123" clipped
        // at the right, so measure with the cell and leave a few points spare.
        let measured = count.stringValue.isEmpty ? 0 : ceil(count.cell?.cellSize.width ?? 0) + 4
        let countWidth = min(110, measured)
        count.frame = NSRect(x: w - 16 - countWidth, y: (h - 18) / 2, width: countWidth, height: 18)
        let fieldRight = countWidth > 0 ? count.frame.minX - 8 : w - 14
        field.frame = NSRect(x: 14, y: (h - 20) / 2, width: max(20, fieldRight - 14), height: 20)
    }

    // MARK: - Keys (from the field)

    func controlTextDidChange(_ obj: Notification) { onChange?(text) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            // Shift-Return arrives as insertNewline too.
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            onStep?(shift ? .up : .down)
        case #selector(NSResponder.moveUp(_:)): onStep?(.up)
        case #selector(NSResponder.moveDown(_:)): onStep?(.down)
        case #selector(NSResponder.cancelOperation(_:)): onClose?()
        default: return TextFieldEditing.doCommand(selector, in: textView)
        }
        return true
    }
}

/// A tab's find state (`TerminalView.find`): the query outlives the bar, the match doesn't.
struct FindState {
    var text = ""
    var match: FindMatch?
    var summary = FindSummary.none
    /// Output arrived since `summary` was counted.
    var summaryStale = false
    var summaryTime: TimeInterval = 0
    var summaryScheduled = false
    /// How long the last full pass over the scrollback took (a new query or a recount after
    /// output). It's linear in the scrollback: about 55 ms for 10,000 lines of 200 columns, and
    /// 0.6 s for 100,000 (release build, M4, Dec 2026); the terminal lock is held meanwhile.
    var passCost: TimeInterval = 0
    /// A search waiting for typing to pause (when passes are slow).
    var pending: DispatchWorkItem?

    var query: FindQuery { FindQuery(text) }

    /// During output the count is redone at most this often, or 10× the last pass's cost if
    /// that's longer, so a big scrollback doesn't stall the terminal (the highlights on
    /// screen are redone every frame; they only search the rows in view).
    var summaryInterval: TimeInterval { max(0.25, passCost * 10) }
    /// Above this pass cost, typing waits for a pause of `typingPause` before searching.
    static let slowPass: TimeInterval = 0.03
    static let typingPause: TimeInterval = 0.15
}

extension TerminalView {
    // MARK: - Menu actions (Edit › Find) and commands

    /// Find… (Cmd-F): opens the bar, or focuses it with its text selected.
    @objc func openFind(_ sender: Any?) {
        if let findBar { findBar.focus(); return }
        guard window != nil else { return }
        closeCommandPalette()
        let bar = FindBar(text: find.text)
        bar.onChange = { [weak self] text in self?.findTextChanged(text) }
        bar.onStep = { [weak self] direction in self?.stepFind(direction) }
        bar.onClose = { [weak self] in self?.closeFind() }
        findBar = bar
        addSubview(bar)
        bar.place(in: self)
        bar.focus()
        if !find.text.isEmpty { findTextChanged(find.text) } // highlight the kept query again
    }

    /// Find Next (Cmd-G): the match below the current one (newer output).
    @objc func findNextMatch(_ sender: Any?) { stepFind(.down) }

    /// Find Previous (Shift-Cmd-G): the match above the current one (older output).
    @objc func findPreviousMatch(_ sender: Any?) { stepFind(.up) }

    /// Use Selection for Find (Cmd-E): the selected text becomes the query (first line only).
    @objc func useSelectionForFind(_ sender: Any?) {
        guard let text = selectedText()?.split(separator: "\n", omittingEmptySubsequences: true).first
        else { NSSound.beep(); return }
        if findBar == nil { openFind(nil) }
        findBar?.text = String(text)
        findTextChanged(String(text))
    }

    func closeFind() {
        guard let bar = findBar else { return }
        findBar = nil
        if bar.isEditing { window?.makeFirstResponder(self) } // before the field editor goes with the bar
        bar.removeFromSuperview()
        find.pending?.cancel()
        find.pending = nil
        session?.engine.endFind()
        find.match = nil
        find.summary = .none
        setNeedsRender()
    }

    // MARK: - Searching

    /// Searches as you type: the current match stays if it still matches (typing extends it),
    /// else the next one below it (or the first in the scrollback).
    private func findTextChanged(_ text: String) {
        find.text = text
        find.pending?.cancel()
        find.pending = nil
        if !text.isEmpty, find.passCost > FindState.slowPass {
            // A big scrollback: search once typing pauses, not on every key.
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.findBar != nil else { return }
                    self.find.pending = nil
                    self.searchAsTyped()
                }
            }
            find.pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + FindState.typingPause, execute: work)
            return
        }
        searchAsTyped()
    }

    private func searchAsTyped() {
        guard let engine = session?.engine else { return }
        if find.text.isEmpty {
            find.match = nil
        } else {
            let start = ProcessInfo.processInfo.systemUptime
            find.match = engine.find(find.query, direction: .down, from: find.match, inclusive: true)
            find.passCost = ProcessInfo.processInfo.systemUptime - start
        }
        refreshFindSummary()
        setNeedsRender()
    }

    private func stepFind(_ direction: FindDirection) {
        if find.pending != nil { // Return before a slow search ran: run it first
            find.pending?.cancel()
            find.pending = nil
            searchAsTyped()
            return
        }
        guard !find.text.isEmpty, let engine = session?.engine else {
            if findBar == nil { openFind(nil) } else { NSSound.beep() }
            return
        }
        // Closed (Cmd-G after Esc): show the bar again, so the matches are highlighted.
        if findBar == nil { openFind(nil) }
        guard let match = engine.find(find.query, direction: direction, from: find.match) else {
            NSSound.beep()
            return
        }
        find.match = match
        refreshFindSummary()
        setNeedsRender()
    }

    private func refreshFindSummary() {
        let start = ProcessInfo.processInfo.systemUptime
        find.summary = session?.engine.findSummary(find.query, current: find.match) ?? .none
        // After output this is the full pass (the list was dropped); otherwise it's cached.
        if find.summaryStale { find.passCost = ProcessInfo.processInfo.systemUptime - start }
        find.summaryStale = false
        find.summaryTime = ProcessInfo.processInfo.systemUptime
        findBar?.show(find.summary)
    }

    /// New output while the bar is open (from `render`): recount, at most every
    /// `FindState.summaryInterval`, with one last count after the output stops.
    func findOutputChanged() {
        guard !find.text.isEmpty else { return }
        find.summaryStale = true
        let wait = find.summaryTime + find.summaryInterval - ProcessInfo.processInfo.systemUptime
        if wait <= 0 {
            refreshFindSummary()
        } else if !find.summaryScheduled {
            find.summaryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.find.summaryScheduled = false
                    if self.find.summaryStale, self.findBar != nil { self.refreshFindSummary() }
                }
            }
        }
    }

    /// This frame's matches on screen (from `decoratedFrame`).
    func findHighlights() -> [FindHighlight] {
        guard !find.text.isEmpty, let engine = session?.engine else { return [] }
        return engine.findHighlights(find.query, current: find.match)
    }
}
