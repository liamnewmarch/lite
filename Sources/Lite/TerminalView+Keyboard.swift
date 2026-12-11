import AppKit
import SwiftTerm
import TermCore

/// Keyboard input.
///
/// Keys go to SwiftTerm's `TerminalKeyboardRouter`, which turns AppKit key events
/// into what the program expects: legacy xterm sequences, or the kitty keyboard
/// protocol once the program enables it (`CSI > flags u`; e.g. Claude Code, so
/// Shift-Enter is distinct from Enter). It also handles Option as Meta (per side),
/// Option-arrow word movement, key repeat/release and modifier-only reports.
///
/// Text goes through `interpretKeyEvents`, i.e. the macOS text input system, which
/// calls back into the `NSTextInputClient` methods below (and they into the router).
/// That's what makes input methods (Chinese/Japanese/Korean), dead keys (Option-E
/// then E = é) and the emoji picker work.
///
/// The user's key bindings (`keybind`) are checked before the router.
///
/// SwiftTerm is imported here only for the router; the engine stays behind
/// `TerminalEngine`. (Our `TerminalView` shadows SwiftTerm's view of the same name.)
extension TerminalView: @MainActor NSTextInputClient, @MainActor TerminalKeyboardHost {
    /// Created on first use; stored untyped in TerminalView.swift, which doesn't
    /// import SwiftTerm.
    private var router: TerminalKeyboardRouter {
        if let r = keyboardRouterStorage as? TerminalKeyboardRouter { return r }
        let r = TerminalKeyboardRouter(host: self)
        keyboardRouterStorage = r
        return r
    }

    override func keyDown(with event: NSEvent) {
        guard let session else { return }
        if !hasMarkedText(), let binding = keyBinding(for: event) {
            perform(binding, session: session)
            return
        }
        // A Cmd shortcut only gets here when no binding or menu item took it, e.g. an
        // unbound Cmd-J, or Cmd-- when Decrease Size is disabled at the minimum font size. Cmd keys
        // never go to the program (the router would type the letter, or send it as Super
        // under the kitty protocol), so do what Mac apps do: beep.
        if event.modifierFlags.contains(.command), !hasMarkedText() {
            NSSound.beep()
            return
        }
        if !hasMarkedText(), let bytes = modifyOtherKeysBytes(event, modes: session.modes) {
            send(bytes)
            return
        }
        router.keyDown(event)
    }

    /// modifyOtherKeys (`CSI > 4 ; v m`, e.g. tmux with its `extkeys` feature): modified keys
    /// that legacy encoding can't tell apart (Shift-Enter, Ctrl-Enter, Ctrl-Shift-A…) are
    /// sent as `CSI 27 ; mod ; code ~` (`KeyEncoder.modifyOtherKeys` decides which). Only
    /// while the program asked for it and the kitty protocol is off (kitty wins). Keys with
    /// their own modifier encoding (arrows, F-keys…) and Option composing a character stay
    /// with the router.
    private func modifyOtherKeysBytes(_ event: NSEvent, modes: TerminalModes) -> [UInt8]? {
        guard modes.modifyOtherKeys > 0, modes.kittyKeyboardFlags == 0 else { return nil }
        let flags = event.modifierFlags
        let scalar: UInt32
        switch specialKey(event) {
        case .enter?: scalar = 13
        case .tab?, .backtab?: scalar = 9
        case .backspace?: scalar = 127
        case .escape?: scalar = 27
        case nil:
            guard let s = event.characters(byApplyingModifiers: flags.contains(.shift) ? [.shift] : []),
                  s.unicodeScalars.count == 1, let first = s.unicodeScalars.first else { return nil }
            scalar = first.value
        default: return nil // arrows, Home/End, Page Up/Down, F-keys, Insert, Delete
        }
        // Option is Alt when it's Meta for this side, or on keys that compose nothing (like the
        // router's optionAsMetaKeyForFunctionalKeys); otherwise it's composing a character.
        let functional = scalar <= 32 || scalar == 127
        let alt = flags.contains(.option) && (functional || optionIsMeta(flags))
        if flags.contains(.option) && !alt { return nil }
        return KeyEncoder.modifyOtherKeys(scalar: scalar, shift: flags.contains(.shift), alt: alt,
                                          ctrl: flags.contains(.control), mode: modes.modifyOtherKeys)
    }

    /// Whether the Option key that's down acts as Meta (`option-as-meta`, per side; the
    /// device-dependent bits say which Option key it is).
    private func optionIsMeta(_ flags: NSEvent.ModifierFlags) -> Bool {
        let left = flags.rawValue & 0x20 != 0, right = flags.rawValue & 0x40 != 0 // NX_DEVICE[LR]ALTKEYMASK
        switch optionAsMeta {
        case .none: return false
        case .both: return true
        case .left: return left || !right
        case .right: return right
        }
    }

    override func keyUp(with event: NSEvent) {
        router.keyUp(event)
        super.keyUp(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        updateHoveredLink(flags: event.modifierFlags) // Cmd shows links under the mouse
        router.flagsChanged(event)
        super.flagsChanged(with: event)
    }

    /// Cmd shortcuts reach views (via this) before the main menu, so a binding like
    /// Cmd-A → Ctrl-A wins over Select All. Unbound keys fall through to the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, !hasMarkedText(), let session else {
            return super.performKeyEquivalent(with: event)
        }
        if let binding = keyBinding(for: event) {
            perform(binding, session: session)
            return true
        }
        return router.performKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

    /// Runs a binding: a command (`new-tab:Work`), or input for the program.
    private func perform(_ binding: KeyBinding, session: TerminalSession) {
        if case .command(let command) = binding.action {
            CommandPerformer.perform(command, in: self)
        } else {
            send(bytes(for: binding, session: session))
        }
    }

    /// A binding's bytes. `key:` actions are encoded as that key press would be: with the
    /// kitty keyboard protocol when the program has turned it on (where e.g. Ctrl-K is
    /// `CSI 107;5u` and a raw `0x0B` may not be understood), otherwise legacy.
    private func bytes(for binding: KeyBinding, session: TerminalSession) -> [UInt8] {
        if case .keys(let chord) = binding.action, let kitty = session.engine.kittyEncodedKey(chord) {
            return kitty
        }
        return binding.bytes(modes: session.modes)
    }

    /// Releases can't be reported for keys still down when focus moves away.
    func keyboardFocusLost() { router.focusLost() }

    /// Called before pasting: a paste isn't a key press.
    func keyboardWillPaste() { router.textWillBePasted() }

    // MARK: - TerminalKeyboardHost

    var keyboardModes: TerminalKeyboardModes {
        let m = session?.modes ?? TerminalModes()
        return TerminalKeyboardModes(kittyFlags: KittyKeyboardFlags(rawValue: m.kittyKeyboardFlags),
                                     applicationCursor: m.applicationCursor,
                                     applicationKeypad: m.applicationKeypad,
                                     backarrowKeyMode: m.backarrowKeyMode)
    }

    /// From `option-as-meta`. The router's Option-Cmd-O toggle is ignored: the
    /// config owns this setting.
    var optionAsMetaKey: Bool {
        get { optionAsMeta != .none }
        set {}
    }

    var optionAsMetaSide: OptionMetaSide {
        switch optionAsMeta {
        case .left: .left
        case .right: .right
        case .both, .none: .both
        }
    }

    /// Option still acts as Alt on keys that compose nothing (arrows, Return, F-keys…),
    /// so Option-Return sends ESC CR (a newline in Claude Code) even when Option
    /// composes characters, as before.
    var optionAsMetaKeyForFunctionalKeys: Bool { true }

    var backspaceSendsControlH: Bool { false }
    /// Cmd shortcuts always go to the menu (or to `keybind`), never to the program.
    var shouldSendCommandKeyToTerminal: ((NSEvent) -> Bool)? { nil }
    /// No bidirectional text support, so arrows are never swapped.
    var swapsHorizontalArrowKeys: Bool { false }

    func keyboardRouterKeyDown(_ event: NSEvent) {}

    func keyboardRouter(send event: TerminalKeyEvent, bytes: [UInt8]) { send(bytes) }

    func keyboardRouter(send bytes: [UInt8]) { send(bytes) }

    func keyboardRouter(sendText text: String) { send(Array(text.utf8)) }

    /// Unmodified Page Up/Down: on the alternate screen (less, vim…) the program gets
    /// the key; otherwise the view scrolls by a page, like Terminal.app.
    func keyboardRouterScrollPage(up: Bool) {
        guard let session else { return }
        if session.modes.alternateScreen {
            send(KeyEncoder.encode(up ? .pageUp : .pageDown, modes: session.modes))
            return
        }
        let engine = session.engine
        let page = max(1, (geometry?.rows ?? 2) - 1)
        engine.scrollViewport(toOffset: engine.viewport.offset + (up ? page : -page))
        setNeedsRender()
    }

    // MARK: - Key bindings

    /// The user's binding for this key press, if any (the last one in the config wins).
    private func keyBinding(for event: NSEvent) -> KeyBinding? {
        guard !keyBindings.isEmpty, event.type == .keyDown else { return nil }
        let flags = event.modifierFlags
        var mods: KeyChord.Modifiers = []
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }
        let key: KeyChord.Key
        if let special = specialKey(event) {
            key = .special(special == .backtab ? .tab : special)
        } else if let base = event.characters(byApplyingModifiers: []), !base.isEmpty {
            key = .character(base.lowercased()) // the unshifted key, so shift+1 is "1" + shift
        } else {
            return nil
        }
        let chord = KeyChord(key: key, modifiers: mods)
        return keyBindings.last { $0.trigger == chord }
    }

    /// Sends input to the program: snaps the view back to the live screen and
    /// restarts the cursor blink, like every terminal.
    func send(_ bytes: [UInt8]) {
        if let sendObserver { sendObserver(bytes); return }
        guard let session, !bytes.isEmpty else { return }
        if session.engine.viewport.offset > 0 {
            session.engine.scrollViewport(toOffset: 0)
            setNeedsRender()
        }
        resetBlink()
        session.write(bytes)
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    private func specialKey(_ event: NSEvent) -> KeyEncoder.Key? {
        if event.keyCode == 53 { return .escape } // no NSEvent.SpecialKey for Escape
        switch event.specialKey {
        case .upArrow?: return .up
        case .downArrow?: return .down
        case .leftArrow?: return .left
        case .rightArrow?: return .right
        case .home?: return .home
        case .end?: return .end
        case .pageUp?: return .pageUp
        case .pageDown?: return .pageDown
        case .insert?, .help?: return .insert
        case .deleteForward?: return .forwardDelete
        case .delete?, .backspace?: return .backspace
        case .carriageReturn?, .enter?, .newline?: return .enter
        case .tab?: return .tab
        case .backTab?: return .backtab
        case .f1?: return .function(1)
        case .f2?: return .function(2)
        case .f3?: return .function(3)
        case .f4?: return .function(4)
        case .f5?: return .function(5)
        case .f6?: return .function(6)
        case .f7?: return .function(7)
        case .f8?: return .function(8)
        case .f9?: return .function(9)
        case .f10?: return .function(10)
        case .f11?: return .function(11)
        case .f12?: return .function(12)
        default: return nil
        }
    }

    // MARK: - NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let hadMarked = hasMarkedText()
        markedText = ""
        if hadMarked { setNeedsRender() }
        guard !text.isEmpty else { return }
        router.insertText(text) // ends any composition; encodes for the kitty protocol if on
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        router.markedTextChanged(composing: !markedText.isEmpty)
        setNeedsRender()
    }

    func unmarkText() {
        markedText = ""
        router.markedTextChanged(composing: false)
        setNeedsRender()
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }

    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: (markedText as NSString).length) : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Where the IME candidate window should appear: at the cursor.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        screenRect(col: grid.cursor.col, row: grid.cursor.row)
    }

    /// Commands the input system produces for keys it doesn't turn into text
    /// (Return, Backspace, arrows…); the router sends the matching key.
    override func doCommand(by selector: Selector) {
        router.doCommand(selector)
    }
}
