// Lite's bridge into SwiftTerm. NOT an upstream file: it lives outside the submodule
// (Vendor/SwiftTerm), but it's compiled into the SwiftTerm module (the SwiftTermBuildInfo
// plugin copies it in) so it can use internal API. Keep it tiny and public-only-what-we-need.
//
// SwiftTerm's own view scrolls via internal API (`lines.count`, `userScrolling`,
// `setViewYDisp`); these wrappers expose the same operations.

extension Terminal {
    /// DECKPAM (internal upstream), for the keyboard router's modes.
    public var liteApplicationKeypad: Bool { applicationKeypad }

    /// Viewport position, in rows.
    /// - offset: how far the view is scrolled back from the live screen (0 = live).
    /// - maxOffset: rows of scrollback available (0 on the alternate screen).
    /// - topRow: "absolute" (scroll-invariant) row of the top visible line; stays
    ///   valid for the same line even as old scrollback is trimmed.
    /// - firstRow/endRow: absolute range of all lines (scrollback + screen).
    public var liteViewport: (offset: Int, maxOffset: Int, topRow: Int, firstRow: Int, endRow: Int) {
        let b = buffer
        let maxOffset = max(0, b.lines.count - rows)
        return (maxOffset - b.yDisp, maxOffset, b.yDisp + b.linesTop, b.linesTop, b.linesTop + b.lines.count)
    }

    /// Scrolls the viewport to `offset` rows back from the live screen (clamped).
    /// While scrolled back, new output doesn't move the view (`userScrolling`).
    public func liteScrollViewport(toOffset offset: Int) {
        let b = buffer
        let maxOffset = max(0, b.lines.count - rows)
        let clamped = max(0, min(offset, maxOffset))
        userScrolling = clamped > 0
        let target = maxOffset - clamped
        if target != b.yDisp {
            setViewYDisp(target)
            refresh(startRow: 0, endRow: rows - 1) // inclusive
        }
    }
}

/// A key for `Terminal.liteKittyEncode` (Lite's `keybind` `key:` actions).
public enum LiteKittyKey: Sendable {
    case character(UnicodeScalar)
    case enter, tab, backspace, escape
    case up, down, left, right, home, end, pageUp, pageDown, insert, delete
    case function(Int)
}

extension Terminal {
    /// Encodes a key press the way SwiftTerm's keyboard router would for the kitty
    /// keyboard protocol in its current flags. nil when the protocol is off (the
    /// caller uses legacy encoding) or the key can't be encoded.
    public func liteKittyEncode(_ key: LiteKittyKey, shift: Bool, alt: Bool, ctrl: Bool) -> [UInt8]? {
        let flags = keyboardEnhancementFlags
        guard !flags.isEmpty else { return nil }
        var mods: KittyKeyboardModifiers = []
        if shift { mods.insert(.shift) }
        if alt { mods.insert(.alt) }
        if ctrl { mods.insert(.ctrl) }
        let kittyKey: KittyKey
        var text: String?
        switch key {
        case .character(let c):
            kittyKey = .unicode(c.value)
            // Plain or shifted characters carry their text, as typed keys do.
            if !alt && !ctrl { text = shift ? String(c).uppercased() : String(c) }
        case .enter: kittyKey = .functional(.enter)
        case .tab: kittyKey = .functional(.tab)
        case .backspace: kittyKey = .functional(.backspace)
        case .escape: kittyKey = .functional(.escape)
        case .up: kittyKey = .functional(.up)
        case .down: kittyKey = .functional(.down)
        case .left: kittyKey = .functional(.left)
        case .right: kittyKey = .functional(.right)
        case .home: kittyKey = .functional(.home)
        case .end: kittyKey = .functional(.end)
        case .pageUp: kittyKey = .functional(.pageUp)
        case .pageDown: kittyKey = .functional(.pageDown)
        case .insert: kittyKey = .functional(.insert)
        case .delete: kittyKey = .functional(.delete)
        case .function(let n):
            let keys: [KittyFunctionalKey] = [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12]
            guard (1...12).contains(n) else { return nil }
            kittyKey = .functional(keys[n - 1])
        }
        let event = KittyKeyEvent(key: kittyKey, modifiers: mods, eventType: .press, text: text,
                                  shiftedKey: nil, baseLayoutKey: nil)
        let encoder = KittyKeyboardEncoder(flags: flags, applicationCursor: applicationCursor,
                                           applicationKeypad: applicationKeypad,
                                           backspaceSendsControlH: backarrowKeyMode)
        return encoder.encode(event)
    }
}

extension Terminal {
    /// Lite's Clear command (like Terminal.app's Cmd-K): scrolls the screen up so the cursor's
    /// line is at the top (the lines above go into scrollback), then discards the scrollback.
    /// The program isn't told; the shell's prompt line stays where the cursor is. Only on the
    /// normal screen: returns false on the alternate one (full-screen programs own it).
    public func liteClearToCursorLine() -> Bool {
        guard !isCurrentBufferAlternate else { return false }
        let b = buffer
        liteScrollViewport(toOffset: 0)
        // Scroll the whole screen, whatever region or margins the program set.
        let (top, bottom, margins) = (b.scrollTop, b.scrollBottom, marginMode)
        b.scrollTop = 0
        b.scrollBottom = rows - 1
        marginMode = false
        for _ in 0..<b.y { scroll() }
        b.scrollTop = top
        b.scrollBottom = bottom
        marginMode = margins
        b.y = 0
        clearScrollback()
        refresh(startRow: 0, endRow: rows - 1)
        return true
    }
}

/// Find in scrollback, on SwiftTerm's own search code (`SearchService`, internal upstream;
/// ported from xterm.js). Rows here are absolute (scroll-invariant, like `liteViewport`);
/// SwiftTerm's are indexes into the current buffer's lines, so the wrapper adds or
/// subtracts `linesTop`. Every call needs `terminalLock` held (the engine holds it).
///
/// One pass over the buffer per query (`findAll`, top to bottom) gives the list of matches,
/// kept until the buffer changes: stepping is then a walk along it and the count is its
/// length. SwiftTerm's own stepping (`findPrevious`/`findNext`) searches line by line and was
/// about 4× slower than that pass when nothing matched (Dec 2026, release, 200×10k lines:
/// 170–220 ms vs 56 ms), which every keystroke paid. Past `limit` matches the pass stops early
/// (cheap) and stepping falls back to SwiftTerm's, which is quick when matches are that dense.
public final class LiteSearch {
    private let terminal: Terminal
    private let service: SearchService
    private let limit: Int
    /// The last pass: up to `limit + 1` matches, top to bottom. nil after `invalidate`.
    private var matches: (term: String, caseSensitive: Bool, results: [SearchResult])?

    init(terminal: Terminal, limit: Int) {
        self.terminal = terminal
        self.limit = limit
        service = SearchService(terminal: terminal)
    }

    private var linesTop: Int { terminal.buffer.linesTop }

    /// The buffer changed (output, resize, clear): drops the match list and SwiftTerm's
    /// cached lines, and its idea of the current match (the caller passes it back to `find`).
    public func invalidate() {
        service.invalidate()
        matches = nil
    }

    private func all(_ term: String, _ caseSensitive: Bool) -> [SearchResult] {
        if let matches, matches.term == term, matches.caseSensitive == caseSensitive { return matches.results }
        let results = service.findAll(term: term, options: SearchOptions(caseSensitive: caseSensitive), limit: limit + 1)
        matches = (term, caseSensitive, results)
        return results
    }

    /// The next match before (`backward`) or after `from`, wrapping around the buffer.
    /// `from` is the current match, or an empty range where the search starts. A match
    /// starting at `from` is kept when `inclusive` (typing extends the current match), else
    /// skipped (stepping). Returns its absolute start and length in cells.
    public func find(_ term: String, caseSensitive: Bool, backward: Bool,
                     from: (row: Int, col: Int, length: Int), inclusive: Bool) -> (row: Int, col: Int, length: Int)? {
        let top = linesTop
        let results = all(term, caseSensitive)
        if results.isEmpty { return nil }
        if results.count <= limit {
            let at = (from.row - top, from.col)
            func key(_ r: SearchResult) -> (Int, Int) { (r.row, r.col) }
            let found: SearchResult
            if backward {
                // The last match before `from` (or at it, when inclusive); else wrap to the last.
                let before = results.last { inclusive ? key($0) <= at : key($0) < at }
                found = before ?? results[results.count - 1]
            } else {
                let after = results.first { inclusive ? key($0) >= at : key($0) > at }
                found = after ?? results[0]
            }
            return (found.row + top, found.col, found.size)
        }
        guard var found = stepWithSwiftTerm(term, caseSensitive: caseSensitive, backward: backward, from: from,
                                            inclusive: inclusive) else { return nil }
        // Stepping must move: SwiftTerm keeps a match at `from` for a term it hasn't seen.
        if !inclusive, found.row == from.row, found.col == from.col,
           let next = stepWithSwiftTerm(term, caseSensitive: caseSensitive, backward: backward, from: from,
                                        inclusive: false) {
            found = next
        }
        return found
    }

    /// More than `limit` matches: SwiftTerm's own stepping from `from`. It keeps a match at
    /// `from` only for a term other than its last one, hence `reset` when inclusive.
    private func stepWithSwiftTerm(_ term: String, caseSensitive: Bool, backward: Bool,
                                   from: (row: Int, col: Int, length: Int),
                                   inclusive: Bool) -> (row: Int, col: Int, length: Int)? {
        let top = linesTop
        if inclusive { service.reset() }
        let start = Position(col: from.col, row: from.row - top)
        let end = service.selectionRange(for: SearchResult(term: term, col: from.col, row: from.row - top,
                                                           size: from.length)).end
        service.updateLastSelection(SearchSelection(start: start, end: end))
        let options = SearchOptions(caseSensitive: caseSensitive)
        var found = backward ? service.findPrevious(term: term, options: options, highlights: nil)
                             : service.findNext(term: term, options: options, highlights: nil)
        // SwiftTerm's backward search doesn't wrap when it starts on the buffer's last row (its
        // wrap-around loop is skipped when `startRow == maxRow`), so going up from a match there
        // found nothing. Searching again from the very end wraps.
        if found == nil, backward {
            service.updateLastSelection(nil)
            found = service.findPrevious(term: term, options: options, highlights: nil)
        }
        guard let found else { return nil }
        return (found.row + top, found.col, found.size)
    }

    /// How many matches there are (at most `limit`; `capped` if there are more), and which of
    /// them starts at `current` (1-based; 0 if none). From the same pass as `find`.
    public func summary(_ term: String, caseSensitive: Bool,
                        current: (row: Int, col: Int)?) -> (index: Int, total: Int, capped: Bool) {
        let results = all(term, caseSensitive)
        let total = min(results.count, limit)
        var index = 0
        if let current, let i = results.prefix(total).firstIndex(where: {
            $0.row == current.row - linesTop && $0.col == current.col
        }) { index = i + 1 }
        return (index, total, results.count > limit)
    }

    /// The matched columns of each row from absolute `firstRow`, `rowCount` rows (joined
    /// across soft wraps). nil when the search ran out of time (SwiftTerm caps it at 4 ms,
    /// since it runs with the lock held).
    public func visibleMatches(_ term: String, caseSensitive: Bool,
                               firstRow: Int, rowCount: Int) -> [[Range<Int>]]? {
        service.visibleMatches(term: term, options: SearchOptions(caseSensitive: caseSensitive),
                               firstRow: firstRow - linesTop, rowCount: rowCount)
    }
}

extension Terminal {
    /// `limit`: how many matches are counted (and stepped through from one list).
    public func liteMakeSearch(limit: Int) -> LiteSearch { LiteSearch(terminal: self, limit: limit) }
}
