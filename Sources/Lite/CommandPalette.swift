import AppKit
import TermCore

/// The command palette (View › Command Palette…, Shift-Cmd-P): a searchable list of Lite's
/// commands on a floating Liquid Glass panel at the top of the tab, over the terminal.
///
/// It lives in the tab's `TerminalView` (each native tab is its own window, so each has its
/// own). Typing filters with `CommandMatcher`; ↑/↓ (Ctrl-P/Ctrl-N) move, Return runs, Esc
/// closes. Running closes the palette first, then runs the command for that tab through
/// `CommandPerformer`, exactly as a key binding would.
///
/// What's available is decided when it opens by validating each command's menu item against this
/// tab (`isEnabled`); the shortcuts shown come from the menus, so they include the user's bindings.
@MainActor
final class CommandPalette: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        let command: LiteCommand
        /// As the menu shows it, e.g. "⇧⌘T"; empty if none.
        let shortcut: String
        let enabled: Bool
    }

    /// Run this command (the palette is still open; the receiver closes it first).
    var onRun: ((LiteCommand) -> Void)?
    /// Esc, or the window lost focus.
    var onClose: (() -> Void)?

    private static let maxWidth: CGFloat = 560
    private static let rowHeight: CGFloat = 28
    private static let visibleRows = 8
    private static let fieldHeight: CGFloat = 48

    private let glass = NSGlassEffectView()
    private let field = NSTextField()
    private let divider = NSBox()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let empty = NSTextField(labelWithString: "No matching commands")
    private let allRows: [Row]
    private var rows: [Row] = []
    private var resignObserver: NSObjectProtocol?

    init(rows: [Row]) {
        allRows = rows
        super.init(frame: .zero)

        glass.style = .regular
        glass.cornerRadius = 14
        let content = NSView()
        glass.contentView = content
        addSubview(glass)

        field.placeholderString = "Search commands"
        field.font = .systemFont(ofSize: 17)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.cell?.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        content.addSubview(field)

        divider.boxType = .separator
        content.addSubview(divider)

        let column = NSTableColumn(identifier: .init("command"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        // Plain (no built-in padding, which left a gap under the divider); `RowView` draws the
        // inset, rounded selection. The one column always fills the width: no sideways scrolling.
        table.style = .plain
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.refusesFirstResponder = true // typing stays in the field
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clickedRow(_:))
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false // nothing of its own over the glass
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        content.addSubview(scroll)

        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        content.addSubview(empty)

        filter()
    }


    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resignObserver.map(NotificationCenter.default.removeObserver)
        resignObserver = nil
        guard let window else { return }
        // Switching tabs (each is its own window), another app, a sheet: close.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.onClose?() } }
    }

    func focus() {
        window?.makeFirstResponder(field)
        TextFieldEditing.prepare(field)
    }

    /// Text editing keys (Cmd-A, Cmd-Left, Cmd-Z…) go to the field, not the menus or bindings.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        TextFieldEditing.performKeyEquivalent(event, in: field) || super.performKeyEquivalent(with: event)
    }

    /// Text typed into the search field from outside (the control interface's `send-text`).
    func insert(_ text: String) {
        if field.currentEditor() == nil { focus() }
        field.currentEditor()?.insertText(text)
    }

    // MARK: - Layout

    /// The list's height: none until something's typed (just the search field, like Spotlight),
    /// then up to `visibleRows` rows.
    private var listHeight: CGFloat {
        field.stringValue.isEmpty ? 0 : CGFloat(max(1, min(rows.count, Self.visibleRows))) * Self.rowHeight + 6
    }

    /// Centred near the top of `view`, below its title/tab bar, as tall as its rows. Call after
    /// adding it to `view`, and again when the view's geometry changes.
    func place(in view: TerminalView) {
        let width = max(120, min(Self.maxWidth, view.bounds.width - 40))
        let height = Self.fieldHeight + (listHeight > 0 ? 1 : 0) + listHeight
        let top = view.bounds.maxY - view.topInset - 12
        frame = NSRect(x: ((view.bounds.width - width) / 2).rounded(), y: (top - height).rounded(),
                       width: width, height: height)
        needsLayout = true
    }

    /// The contents, from the palette's own size (Auto Layout sets that).
    override func layout() {
        super.layout()
        let (w, h, list) = (bounds.width, bounds.height, listHeight)
        glass.frame = bounds
        field.frame = NSRect(x: 16, y: h - Self.fieldHeight + 12, width: w - 32, height: 24)
        divider.frame = NSRect(x: 0, y: h - Self.fieldHeight - 1, width: w, height: 1)
        divider.isHidden = list == 0
        // Rows start right under the divider; the 6 pt below the last one balances the corners.
        scroll.frame = NSRect(x: 0, y: 6, width: w, height: max(0, list - 6))
        empty.frame = NSRect(x: 16, y: (list - 20) / 2, width: w - 32, height: 20)
        table.sizeLastColumnToFit()
    }

    // MARK: - Filtering

    private func filter() {
        let ranked = CommandMatcher.rank(allRows.map(\.command), query: field.stringValue, recent: Self.recent)
        let byName = Dictionary(allRows.map { ($0.command.name, $0) }, uniquingKeysWith: { a, _ in a })
        // Commands that can't run now go last (they stay visible, dimmed).
        rows = field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty ? []
            : ranked.compactMap { byName[$0.name] }.filter(\.enabled) + ranked.compactMap { byName[$0.name] }.filter { !$0.enabled }
        table.reloadData()
        let typed = !field.stringValue.isEmpty
        empty.isHidden = !rows.isEmpty || !typed
        scroll.isHidden = rows.isEmpty
        select(0)
        if let view = superview as? TerminalView { place(in: view) }
        needsLayout = true
    }

    func controlTextDidChange(_ obj: Notification) { filter() }

    private func select(_ row: Int) {
        guard !rows.isEmpty else { return }
        let r = max(0, min(row, rows.count - 1))
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    // MARK: - Keys (from the search field)

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): select(table.selectedRow - 1)
        case #selector(NSResponder.moveDown(_:)): select(table.selectedRow + 1)
        case #selector(NSResponder.insertNewline(_:)): run(table.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)): onClose?()
        default: return TextFieldEditing.doCommand(selector, in: textView)
        }
        return true
    }

    @objc private func clickedRow(_ sender: Any?) {
        if table.clickedRow >= 0 { run(table.clickedRow) }
    }

    private func run(_ index: Int) {
        guard rows.indices.contains(index) else { NSSound.beep(); return }
        let row = rows[index]
        guard row.enabled else { NSSound.beep(); return }
        Self.remember(row.command)
        onRun?(row.command)
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    /// Rows are laid out by hand (autoresizing), not with constraints: the first constraint in a
    /// window switches it to Auto Layout, which turned the palette's hand-set frame into
    /// constraints with stale values and moved it a window's height down, off screen, the first
    /// time it opened in each window.
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let width = tableColumn?.width ?? tableView.bounds.width
        let pad = RowView.inset + 8
        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: width, height: Self.rowHeight))
        let shortcut = label(r.shortcut, color: r.enabled ? .secondaryLabelColor : .tertiaryLabelColor)
        shortcut.alignment = .right
        let shortcutWidth = ceil(shortcut.intrinsicContentSize.width)
        shortcut.frame = centred(x: width - pad - shortcutWidth, width: shortcutWidth, label: shortcut)
        shortcut.autoresizingMask = [.minXMargin]
        let title = label(r.command.title, color: r.enabled ? .labelColor : .tertiaryLabelColor)
        title.frame = centred(x: pad, width: max(0, width - 2 * pad - shortcutWidth - 12), label: title)
        title.autoresizingMask = [.width]
        cell.addSubview(title)
        cell.addSubview(shortcut)
        return cell
    }

    private func label(_ text: String, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 13)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    /// A label's frame at `x`, centred vertically in a row.
    private func centred(x: CGFloat, width: CGFloat, label: NSTextField) -> NSRect {
        let h = ceil(label.intrinsicContentSize.height)
        return NSRect(x: x, y: ((Self.rowHeight - h) / 2).rounded(), width: width, height: h)
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RowView() }

    /// A row whose selection is a soft rounded highlight inset from the panel's edges (like
    /// Spotlight's), so the text keeps its colours in light and dark mode.
    private final class RowView: NSTableRowView {
        static let inset: CGFloat = 6
        override func drawSelection(in dirtyRect: NSRect) {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: Self.inset, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
    }

    // MARK: - Contents

    /// Every command but the palette itself, with its menu item's shortcut and whether it can
    /// run now in `view`'s tab.
    static func currentRows(for view: TerminalView) -> [Row] {
        var items: [String: NSMenuItem] = [:]
        if let main = NSApp.mainMenu {
            for item in MainMenu.allItems(in: main) {
                guard let id = item.identifier?.rawValue, id.hasPrefix("lite.cmd.") else { continue }
                let name = String(id.dropFirst("lite.cmd.".count))
                if items[name] == nil { items[name] = item }
            }
        }
        return LiteCommand.all.filter { $0 != .commandPalette }.map { command in
            let item = items[command.name]
            return Row(command: command,
                       shortcut: item.map { shortcutGlyphs($0.keyEquivalent, $0.keyEquivalentModifierMask) } ?? "",
                       enabled: item.map { isEnabled($0, in: view) } ?? true)
        }
    }

    /// Whether `item` can act on `view`'s tab, asking whoever would handle its action there.
    ///
    /// Not `NSMenu.update()`: menus validate along the *key window's* responder chain, so with
    /// no key window (Lite in the background, driven by `lite send-keys`) every command was
    /// disabled and Return in the palette only beeped. This follows the same path as running
    /// it: the tab's responders (view, superviews, window), then its window's delegate and
    /// controller, then the app and its delegate.
    private static func isEnabled(_ item: NSMenuItem, in view: TerminalView) -> Bool {
        guard let action = item.action else { return item.isEnabled }
        if let target = item.target { return validate(item, by: target) }
        var candidates: [AnyObject] = []
        var responder: NSResponder? = view
        while let r = responder { candidates.append(r); responder = r.nextResponder }
        if let window = view.window {
            if let delegate = window.delegate { candidates.append(delegate) }
            if let controller = window.windowController { candidates.append(controller) }
        }
        candidates.append(NSApp)
        if let delegate = NSApp.delegate { candidates.append(delegate) }
        guard let handler = candidates.first(where: { $0.responds(to: action) }) else { return false }
        return validate(item, by: handler)
    }

    private static func validate(_ item: NSMenuItem, by handler: AnyObject) -> Bool {
        if let v = handler as? NSMenuItemValidation { return v.validateMenuItem(item) }
        if let v = handler as? NSUserInterfaceValidations { return v.validateUserInterfaceItem(item) }
        return true
    }

    /// A key equivalent as menus show it: ⌃⌥⇧⌘ then the key ("⇧⌘T", "⌘↩", "⌥⌘F5").
    static func shortcutGlyphs(_ key: String, _ mask: NSEvent.ModifierFlags) -> String {
        guard !key.isEmpty else { return "" }
        var mods = mask
        if key != key.lowercased() { mods.insert(.shift) } // "T" is Shift-T
        var out = ""
        if mods.contains(.control) { out += "⌃" }
        if mods.contains(.option) { out += "⌥" }
        if mods.contains(.shift) { out += "⇧" }
        if mods.contains(.command) { out += "⌘" }
        let scalar = key.unicodeScalars.first!.value
        switch scalar {
        case 0x0D, 0x03: out += "↩"
        case 0x09: out += "⇥"
        case 0x1B: out += "⎋"
        case 0x08, 0x7F: out += "⌫"
        case 0x20: out += "Space"
        case 0xF700: out += "↑"
        case 0xF701: out += "↓"
        case 0xF702: out += "←"
        case 0xF703: out += "→"
        case 0xF704...0xF70F: out += "F\(scalar - 0xF703)"
        case 0xF728: out += "⌦"
        case 0xF729: out += "↖"
        case 0xF72B: out += "↘"
        case 0xF72C: out += "⇞"
        case 0xF72D: out += "⇟"
        default: out += key.uppercased()
        }
        return out
    }

    // MARK: - Recent commands

    private static let recentKey = "PaletteRecent"
    private static let recentLimit = 8

    /// Names of the commands last run from the palette, most recent first.
    static var recent: [String] { UserDefaults.standard.stringArray(forKey: recentKey) ?? [] }

    private static func remember(_ command: LiteCommand) {
        let list = [command.name] + recent.filter { $0 != command.name }
        UserDefaults.standard.set(Array(list.prefix(recentLimit)), forKey: recentKey)
    }
}

extension TerminalView {
    /// View › Command Palette… (Shift-Cmd-P) and the `command-palette` command: opens the
    /// palette over this tab, or closes it.
    @objc func toggleCommandPalette(_ sender: Any?) {
        if commandPalette != nil { closeCommandPalette() } else { openCommandPalette() }
    }

    func openCommandPalette() {
        guard window != nil, commandPalette == nil else { return }
        closeFind() // one panel at a time
        let palette = CommandPalette(rows: CommandPalette.currentRows(for: self)) // before the field takes focus
        palette.onClose = { [weak self] in self?.closeCommandPalette() }
        palette.onRun = { [weak self] command in
            guard let self else { return }
            closeCommandPalette()
            CommandPerformer.perform(command, in: self)
        }
        commandPalette = palette
        addSubview(palette)
        palette.place(in: self)
        palette.focus()
    }

    func closeCommandPalette() {
        guard let palette = commandPalette else { return }
        commandPalette = nil
        window?.makeFirstResponder(self) // before the field editor goes with the palette
        palette.removeFromSuperview()
    }
}
