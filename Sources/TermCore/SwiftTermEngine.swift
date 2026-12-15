import Foundation
import SwiftTerm

/// `TerminalEngine` backed by SwiftTerm's `Terminal` (parser + buffers only; none of
/// SwiftTerm's views or its PTY code). This is the only file that imports SwiftTerm.
///
/// Locking: SwiftTerm's own `terminalLock` (FIFO-fair, so a busy PTY thread can't
/// starve the main thread) guards all access. Delegate callbacks run with that
/// lock held, so they only touch our own fields or hop elsewhere asynchronously.
public final class SwiftTermEngine: TerminalEngine, @unchecked Sendable {
    private let terminal: Terminal
    private let delegate: Delegate // Terminal holds its delegate weakly

    // Guarded by terminal.terminalLock:
    private var needsFullSnapshot = true
    private var modifyOtherKeys = ModifyOtherKeysScanner()
    /// SwiftTerm's search, while the find bar is open (nil otherwise: nothing to invalidate).
    private var search: LiteSearch?
    private let events: TerminalEngineEvents

    public init(cols: Int, rows: Int, scrollback: Int = 10_000,
                cursorStyle: CursorState.Style = .block, cursorBlink: Bool = false,
                events: TerminalEngineEvents) {
        self.events = events
        delegate = Delegate(events: events)
        delegate.cursorStyle = cursorStyle == .hollowBlock ? .block : cursorStyle
        delegate.cursorBlinking = cursorBlink
        var options = TerminalOptions.default
        options.cols = max(cols, 1)
        options.rows = max(rows, 1)
        options.scrollback = scrollback
        options.termName = "xterm-256color"
        // The style programs get back on DECSCUSR 0 ("reset to default").
        options.cursorStyle = switch (cursorStyle, cursorBlink) {
        case (.bar, true): .blinkBar
        case (.bar, false): .steadyBar
        case (.underline, true): .blinkUnderline
        case (.underline, false): .steadyUnderline
        case (_, true): .blinkBlock
        case (_, false): .steadyBlock
        }
        terminal = Terminal(delegate: delegate, options: options)
        // OSC 9: SwiftTerm only understands `9;4;…` (progress). Notifications (iTerm2's form,
        // e.g. Claude Code's "iterm2" channel) come here; registered handlers win over its own.
        terminal.registerOscHandler(code: 9) { data in
            if let n = TerminalNotification.osc9(String(decoding: data, as: UTF8.self)) { events.notify(n) }
        }
    }

    public var cols: Int { terminal.terminalLock.withLock { terminal.cols } }
    public var rows: Int { terminal.terminalLock.withLock { terminal.rows } }

    public func feed(_ bytes: UnsafeRawBufferPointer) {
        let slice = ArraySlice(bytes.bindMemory(to: UInt8.self))
        let reply = terminal.terminalLock.withLock {
            // modifyOtherKeys first: SwiftTerm ignores it (see ModifyOtherKeysScanner).
            let reply = modifyOtherKeys.scan(bytes)
            search?.invalidate()
            terminal.feed(buffer: slice)
            return reply
        }
        if !reply.isEmpty { events.reply(reply) }
    }

    public func resize(cols: Int, rows: Int) {
        terminal.terminalLock.withLock {
            terminal.resize(cols: max(cols, 1), rows: max(rows, 1))
            search?.invalidate()
            needsFullSnapshot = true
        }
    }

    public var modes: TerminalModes {
        terminal.terminalLock.withLock {
            var m = TerminalModes()
            m.applicationCursor = terminal.applicationCursor
            m.bracketedPaste = terminal.bracketedPasteMode
            m.alternateScreen = terminal.isCurrentBufferAlternate
            let mouse = terminal.mouseMode
            m.mouseReporting = mouse != .off
            m.mouseDrag = mouse.sendButtonTracking()
            m.mouseMotion = mouse.sendMotionEvent()
            m.kittyKeyboardFlags = terminal.keyboardEnhancementFlags.rawValue
            m.modifyOtherKeys = modifyOtherKeys.mode
            m.applicationKeypad = terminal.liteApplicationKeypad
            m.backarrowKeyMode = terminal.backarrowKeyMode
            return m
        }
    }

    @discardableResult
    public func snapshot(into grid: inout GridSnapshot) -> Bool {
        terminal.terminalLock.withLock {
            let cols = terminal.cols, rows = terminal.rows
            // Synchronized output (DECSET 2026): the program is mid-update, so keep showing
            // the last frame (tmux, Helix and others redraw inside it to avoid tearing).
            // The changes stay pending until it ends; SwiftTerm ends it after 1 s regardless.
            // A resize can't wait: the grid must match the new size.
            if terminal.synchronizedOutputActive, !needsFullSnapshot, grid.cols == cols, grid.rows == rows {
                return false
            }
            var changedRows: ClosedRange<Int>?
            if needsFullSnapshot || grid.cols != cols || grid.rows != rows {
                grid = GridSnapshot(cols: cols, rows: rows)
                changedRows = rows > 0 ? 0...(rows - 1) : nil
                needsFullSnapshot = false
            } else if let r = terminal.getUpdateRange() {
                let lo = max(0, r.startY), hi = min(rows - 1, r.endY)
                changedRows = lo <= hi ? lo...hi : nil
            }
            terminal.clearUpdateRange()

            if let changedRows {
                for row in changedRows { convertRow(row, cols: cols, into: &grid) }
            }

            let old = grid.cursor
            let pos = terminal.getCursorLocation()
            // The cursor is relative to the live screen; when scrolled back by `offset`
            // rows it moves down the view, and off it entirely past the bottom.
            let viewRow = pos.y + terminal.liteViewport.offset
            grid.cursor = CursorState(
                col: min(max(pos.x, 0), cols - 1),
                row: min(max(viewRow, 0), rows - 1),
                visible: delegate.cursorVisible && viewRow < rows, // DECTCEM, or scrolled off
                style: delegate.cursorStyle,
                blinking: delegate.cursorBlinking
            )
            return changedRows != nil || grid.cursor != old
        }
    }

    // MARK: - Scrollback

    public var viewport: Viewport {
        terminal.terminalLock.withLock {
            let v = terminal.liteViewport
            return Viewport(offset: v.offset, maxOffset: v.maxOffset, topRow: v.topRow,
                            firstRow: v.firstRow, endRow: v.endRow)
        }
    }

    public func scrollViewport(toOffset offset: Int) {
        terminal.terminalLock.withLock { terminal.liteScrollViewport(toOffset: offset) }
    }

    // MARK: - Text

    public func line(absoluteRow: Int) -> (cells: [String], wrapsIntoNext: Bool)? {
        terminal.terminalLock.withLock { lineLocked(absoluteRow) }
    }

    public func text(from start: GridPoint, to end: GridPoint) -> String {
        terminal.terminalLock.withLock {
            let (a, b) = start <= end ? (start, end) : (end, start)
            var out = ""
            var row = a.row
            while row <= b.row {
                guard let (cells, wraps) = lineLocked(row) else { row += 1; continue }
                let lo = row == a.row ? max(0, a.col) : 0
                let hi = row == b.row ? min(cells.count - 1, b.col) : cells.count - 1
                var piece = lo <= hi ? cells[lo...hi].joined() : ""
                let continues = wraps && row != b.row
                if !continues {
                    while piece.last == " " { piece.removeLast() }
                }
                out += piece
                if row != b.row && !continues { out += "\n" }
                row += 1
            }
            return out
        }
    }

    public func linkCandidate(at point: GridPoint) -> LinkCandidate? {
        terminal.terminalLock.withLock {
            guard let line = terminal.getScrollInvariantLine(row: point.row),
                  point.col >= 0, point.col < line.count else { return nil }
            if let uri = hyperlink(line[point.col]) {
                return hyperlinkSpan(uri: uri, at: point)
            }
            // The logical line: up while this row continues the one above, down while the next
            // row continues this one.
            var first = point.row
            while point.row - first < LinkCandidate.maxRows,
                  terminal.getScrollInvariantLine(row: first)?.isWrapped == true,
                  terminal.getScrollInvariantLine(row: first - 1) != nil { first -= 1 }
            var cells: [String] = [], points: [GridPoint] = []
            var index = 0
            var row = first
            while let (rowCells, wraps) = lineLocked(row) {
                if row == point.row { index = cells.count + min(point.col, rowCells.count - 1) }
                cells += rowCells
                points += rowCells.indices.map { GridPoint(row: row, col: $0) }
                guard wraps, row - point.row < LinkCandidate.maxRows else { break }
                row += 1
            }
            return .text(cells: cells, points: points, index: index)
        }
    }

    /// The URI of an OSC 8 hyperlink on this cell (SwiftTerm stores "params;URI").
    private func hyperlink(_ cd: CharData) -> String? {
        guard cd.hasPayload, let payload = cd.getPayload() as? String,
              let sep = payload.firstIndex(of: ";") else { return nil }
        let uri = payload[payload.index(after: sep)...]
        return uri.isEmpty ? nil : String(uri)
    }

    /// The cells around `point` that carry the same hyperlink, across soft-wrapped rows.
    private func hyperlinkSpan(uri: String, at point: GridPoint) -> LinkCandidate {
        func same(_ p: GridPoint) -> Bool {
            guard let line = terminal.getScrollInvariantLine(row: p.row), p.col >= 0, p.col < line.count else { return false }
            return hyperlink(line[p.col]) == uri
        }
        func step(_ p: GridPoint, by d: Int) -> GridPoint? {
            guard let line = terminal.getScrollInvariantLine(row: p.row) else { return nil }
            let col = p.col + d
            if col >= 0 && col < line.count { return GridPoint(row: p.row, col: col) }
            if d < 0, line.isWrapped, let above = terminal.getScrollInvariantLine(row: p.row - 1) {
                return GridPoint(row: p.row - 1, col: above.count - 1)
            }
            if d > 0, terminal.getScrollInvariantLine(row: p.row + 1)?.isWrapped == true {
                return GridPoint(row: p.row + 1, col: 0)
            }
            return nil
        }
        var start = point, end = point
        while abs(start.row - point.row) <= LinkCandidate.maxRows, let p = step(start, by: -1), same(p) { start = p }
        while abs(end.row - point.row) <= LinkCandidate.maxRows, let p = step(end, by: 1), same(p) { end = p }
        return .hyperlink(url: uri, start: start, end: end)
    }

    private func lineLocked(_ absoluteRow: Int) -> (cells: [String], wrapsIntoNext: Bool)? {
        guard let line = terminal.getScrollInvariantLine(row: absoluteRow) else { return nil }
        var cells: [String] = []
        cells.reserveCapacity(line.count)
        var previousWide = false
        for col in 0..<line.count {
            let cd = line[col]
            if cd.width == 0 && previousWide {
                cells.append("")
            } else {
                let t = cd.getText()
                cells.append(t == "\0" || t.isEmpty ? " " : t)
            }
            previousWide = cd.width == 2
        }
        let wraps = terminal.getScrollInvariantLine(row: absoluteRow + 1)?.isWrapped ?? false
        return (cells, wraps)
    }

    // MARK: - Mouse reporting

    public func sendMouse(_ e: MouseReport) {
        terminal.terminalLock.withLock {
            let mode = terminal.mouseMode
            var flags: Int
            switch e.kind {
            case .press:
                guard mode.sendButtonPress() else { return }
                flags = terminal.encodeButton(button: e.button, release: false, shift: e.shift, meta: e.option, control: e.control)
            case .release:
                guard mode.sendButtonRelease() else { return }
                flags = terminal.encodeButton(button: e.button, release: true, shift: e.shift, meta: e.option, control: e.control)
            case .drag:
                guard mode.sendButtonTracking() else { return }
                flags = terminal.encodeButton(button: e.button, release: false, shift: e.shift, meta: e.option, control: e.control) | 32
            case .move:
                guard mode.sendMotionEvent() else { return }
                // "No button" (3) + motion (32), plus modifier bits.
                flags = (terminal.encodeButton(button: 0, release: false, shift: e.shift, meta: e.option, control: e.control) & ~3) | 3 | 32
            case .scrollUp, .scrollDown:
                guard mode.sendButtonPress() else { return }
                flags = terminal.encodeButton(button: e.kind == .scrollUp ? 4 : 5, release: false,
                                              shift: e.shift, meta: e.option, control: e.control)
            }
            let col = max(0, min(e.col, terminal.cols - 1)), row = max(0, min(e.row, terminal.rows - 1))
            terminal.sendEvent(buttonFlags: flags, x: col, y: row) // reply → Delegate.send → PTY
        }
    }

    // MARK: - Find

    public func find(_ query: FindQuery, direction: FindDirection, from: FindMatch?, inclusive: Bool) -> FindMatch? {
        guard !query.isEmpty else { return nil }
        return terminal.terminalLock.withLock {
            if search == nil { search = terminal.liteMakeSearch(limit: FindSummary.limit) }
            let alternate = terminal.isCurrentBufferAlternate
            let v = terminal.liteViewport, rows = terminal.rows, cols = terminal.cols
            let start: (row: Int, col: Int, length: Int)
            var inclusive = inclusive
            if let from = usable(from, viewport: v) {
                start = (from.start.row, from.start.col, from.length)
            } else if direction == .up {
                start = (v.endRow - 1, cols, 0) // the end of the buffer
                inclusive = true
            } else {
                start = (v.firstRow, 0, 0) // the start of the buffer, which may itself match
                inclusive = true
            }
            guard let found = search?.find(query.text, caseSensitive: query.caseSensitive,
                                           backward: direction == .up, from: start,
                                           inclusive: inclusive) else { return nil }
            let match = FindMatch(start: GridPoint(row: found.row, col: found.col), length: found.length,
                                  alternateScreen: alternate)
            // Scroll only if it's out of view, putting it a third of the way down.
            let lastRow = found.row + (found.col + max(found.length, 1) - 1) / max(cols, 1)
            if found.row < v.topRow || lastRow >= v.topRow + rows {
                let top = found.row - rows / 3
                terminal.liteScrollViewport(toOffset: v.maxOffset - (top - v.firstRow))
            }
            return match
        }
    }

    public func findSummary(_ query: FindQuery, current: FindMatch?) -> FindSummary {
        guard !query.isEmpty else { return .none }
        return terminal.terminalLock.withLock {
            if search == nil { search = terminal.liteMakeSearch(limit: FindSummary.limit) }
            let current = usable(current, viewport: terminal.liteViewport)
            let s = search!.summary(query.text, caseSensitive: query.caseSensitive,
                                    current: current.map { ($0.start.row, $0.start.col) })
            return FindSummary(index: s.index, total: s.total, capped: s.capped)
        }
    }

    public func findHighlights(_ query: FindQuery, current: FindMatch?) -> [FindHighlight] {
        guard !query.isEmpty else { return [] }
        return terminal.terminalLock.withLock {
            if search == nil { search = terminal.liteMakeSearch(limit: FindSummary.limit) }
            let v = terminal.liteViewport, cols = terminal.cols
            guard let rows = search?.visibleMatches(query.text, caseSensitive: query.caseSensitive,
                                                    firstRow: v.topRow, rowCount: terminal.rows) else { return [] }
            // The current match's cells, counted along the line (it may wrap onto later rows).
            let currentCells = usable(current, viewport: v).map { m -> Range<Int> in
                let first = m.start.row * cols + m.start.col
                return first..<(first + max(m.length, 1))
            }
            var out: [FindHighlight] = []
            for (i, ranges) in rows.enumerated() {
                let base = (v.topRow + i) * cols
                for r in ranges {
                    let isCurrent = currentCells?.overlaps((base + r.lowerBound)..<(base + r.upperBound)) ?? false
                    out.append(FindHighlight(row: i, cols: r, isCurrent: isCurrent))
                }
            }
            return out
        }
    }

    public func endFind() {
        terminal.terminalLock.withLock { search = nil }
    }

    /// `match` if it still refers to a line in the current buffer (lock held). A match from
    /// the other screen (a program switched between the normal and alternate one) or one
    /// trimmed off the top of the scrollback is no use as a starting point.
    private func usable(_ match: FindMatch?,
                        viewport v: (offset: Int, maxOffset: Int, topRow: Int, firstRow: Int, endRow: Int)) -> FindMatch? {
        guard let match, match.alternateScreen == terminal.isCurrentBufferAlternate,
              match.start.row >= v.firstRow, match.start.row < v.endRow else { return nil }
        return match
    }

    // MARK: - Keys

    public func clearScrollbackAndScreen() -> Bool {
        terminal.terminalLock.withLock {
            guard terminal.liteClearToCursorLine() else { return false }
            search?.invalidate()
            needsFullSnapshot = true
            return true
        }
    }

    public func kittyEncodedKey(_ chord: KeyChord) -> [UInt8]? {
        let key: LiteKittyKey
        switch chord.key {
        case .character(let c):
            guard let scalar = c.unicodeScalars.first else { return nil }
            key = .character(scalar)
        case .special(let k):
            switch k {
            case .enter: key = .enter
            case .tab: key = .tab
            case .backtab: return nil
            case .backspace: key = .backspace
            case .escape: key = .escape
            case .up: key = .up
            case .down: key = .down
            case .left: key = .left
            case .right: key = .right
            case .home: key = .home
            case .end: key = .end
            case .pageUp: key = .pageUp
            case .pageDown: key = .pageDown
            case .insert: key = .insert
            case .forwardDelete: key = .delete
            case .function(let n): key = .function(n)
            case .text: return nil
            }
        }
        let m = chord.modifiers
        return terminal.terminalLock.withLock {
            terminal.liteKittyEncode(key, shift: m.contains(.shift), alt: m.contains(.option), ctrl: m.contains(.control))
        }
    }

    // MARK: - Conversion (lock held)

    private func convertRow(_ row: Int, cols: Int, into grid: inout GridSnapshot) {
        grid.clearClusters(row: row)
        guard let line = terminal.getLine(row: row) else {
            for col in 0..<cols { grid[col, row] = .blank }
            return
        }
        let count = min(cols, line.count)
        var previousWide = false
        for col in 0..<count {
            let cd = line[col]
            let attr = cd.attribute
            var attrs = Self.attributes(attr)
            let width = cd.width
            if width == 2 {
                attrs.insert(.wide)
            } else if width == 0 && previousWide {
                attrs.insert(.wideTrailer)
            }
            previousWide = width == 2

            var cell = Cell(fg: Self.color(attr.fg), bg: Self.color(attr.bg), attrs: attrs)
            if attrs.contains(.underline) {
                cell.underlineStyle = Self.underlineStyle(attr.underlineStyle)
                cell.underlineColor = attr.underlineColor.map(Self.color) ?? .default
            }
            if !attrs.contains(.wideTrailer) {
                // getText() is the only public accessor; for single scalars it's an
                // inline small String (no allocation).
                let text = cd.getText()
                let scalars = text.unicodeScalars
                cell.scalar = scalars.first?.value ?? 0
                if !cd.isSimpleRune && scalars.count > 1 {
                    cell.cluster = 1
                    grid.clusters[row * cols + col] = text
                }
            }
            grid[col, row] = cell
        }
        for col in count..<cols { grid[col, row] = .blank }
    }

    private static func color(_ c: Attribute.Color) -> TermColor {
        switch c {
        case .defaultColor: .default
        case .defaultInvertedColor: .defaultInverted
        case .ansi256(let code): .indexed(code)
        case .trueColor(let r, let g, let b): .rgb(r, g, b)
        }
    }

    private static func underlineStyle(_ s: SwiftTerm.UnderlineStyle) -> TermCore.UnderlineStyle {
        switch s {
        case .none, .single: .single // plain SGR 4 sets only the style bit
        case .double: .double
        case .curly: .curly
        case .dotted: .dotted
        case .dashed: .dashed
        }
    }

    private static func attributes(_ attr: Attribute) -> CellAttributes {
        let s = attr.style
        var a: CellAttributes = []
        if s.contains(.bold) { a.insert(.bold) }
        if s.contains(.italic) { a.insert(.italic) }
        if s.contains(.underline) || attr.underlineStyle != .none { a.insert(.underline) }
        if s.contains(.crossedOut) { a.insert(.strikethrough) }
        if s.contains(.inverse) { a.insert(.inverse) }
        if s.contains(.dim) { a.insert(.dim) }
        if s.contains(.invisible) { a.insert(.invisible) }
        return a
    }

    // MARK: - Delegate

    /// Receives SwiftTerm callbacks (with the terminal lock held).
    private final class Delegate: TerminalDelegate {
        let events: TerminalEngineEvents
        var cursorVisible = true
        var cursorStyle: CursorState.Style = .block
        var cursorBlinking = false

        init(events: TerminalEngineEvents) { self.events = events }

        func send(source: Terminal, data: ArraySlice<UInt8>) { events.reply(Array(data)) }
        func setTerminalTitle(source: Terminal, title: String) { events.title(title) }
        func bell(source: Terminal) { events.bell() }
        /// OSC 777 `notify;title;body`.
        func notify(source: Terminal, title: String, body: String) {
            events.notify(TerminalNotification(title: title, body: body))
        }
        func synchronizedOutputChanged(source: Terminal, active: Bool) {
            if !active { events.redraw() }
        }
        // OSC 52 (SwiftTerm parses it and decodes the base64).
        func clipboardCopy(source: Terminal, content: TerminalData) {
            events.clipboardCopy(String(decoding: content, as: UTF8.self))
        }
        /// Claims every read, so SwiftTerm's synchronous `clipboardRead` (on the PTY thread,
        /// lock held) is never used; the host replies later, or not at all.
        func clipboardReadRequest(source: Terminal, selection: String) -> Bool {
            events.clipboardRead(selection)
            return true
        }
        func showCursor(source: Terminal) { cursorVisible = true }
        func hideCursor(source: Terminal) { cursorVisible = false }
        func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
            switch newStyle {
            case .blinkBlock, .steadyBlock: cursorStyle = .block
            case .blinkUnderline, .steadyUnderline: cursorStyle = .underline
            case .blinkBar, .steadyBar: cursorStyle = .bar
            }
            switch newStyle {
            case .blinkBlock, .blinkUnderline, .blinkBar: cursorBlinking = true
            case .steadyBlock, .steadyUnderline, .steadyBar: cursorBlinking = false
            }
        }
    }
}
