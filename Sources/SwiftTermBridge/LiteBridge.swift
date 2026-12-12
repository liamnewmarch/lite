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
