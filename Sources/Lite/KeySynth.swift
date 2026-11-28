import AppKit
import Carbon.HIToolbox
import TermCore

/// Turns a key chord (`ctrl+c`, `shift+enter`, `cmd+k`) into the `NSEvent`s a US
/// keyboard would produce, so the control interface's `send-keys` goes through the
/// real keyboard path: key bindings, the menu, SwiftTerm's router (legacy keys or the
/// kitty protocol) and the text input system.
///
/// Characters follow the US layout. Option produces the plain character (it doesn't
/// compose: there's no layout to ask), which matters only with Option not as Meta.
@MainActor
enum KeySynth {
    /// Key down and key up for `chord`, for `window`; nil if the key has no US key code.
    static func events(for chord: KeyChord, window: NSWindow?) -> (down: NSEvent, up: NSEvent)? {
        guard let (code, chars, ignoring, extraFlags) = keyInfo(chord) else { return nil }
        var flags = extraFlags
        if chord.modifiers.contains(.command) { flags.insert(.command) }
        if chord.modifiers.contains(.control) { flags.insert(.control) }
        if chord.modifiers.contains(.option) { flags.insert(.option) }
        if chord.modifiers.contains(.shift) { flags.insert(.shift) }
        func make(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                             timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window?.windowNumber ?? 0, context: nil, characters: chars,
                             charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: code)
        }
        guard let down = make(.keyDown), let up = make(.keyUp) else { return nil }
        return (down, up)
    }

    /// (key code, characters, characters ignoring modifiers, extra flags).
    private static func keyInfo(_ chord: KeyChord) -> (UInt16, String, String, NSEvent.ModifierFlags)? {
        let shift = chord.modifiers.contains(.shift)
        let control = chord.modifiers.contains(.control)
        func fn(_ scalar: Int) -> String { String(Character(Unicode.Scalar(scalar)!)) }
        switch chord.key {
        case .special(let key):
            let arrows: NSEvent.ModifierFlags = [.function, .numericPad]
            switch key {
            case .enter: return (UInt16(kVK_Return), "\r", "\r", [])
            case .tab, .backtab:
                return shift || key == .backtab ? (UInt16(kVK_Tab), "\u{19}", "\u{19}", []) : (UInt16(kVK_Tab), "\t", "\t", [])
            case .backspace: return (UInt16(kVK_Delete), "\u{7F}", "\u{7F}", [])
            case .escape: return (UInt16(kVK_Escape), "\u{1B}", "\u{1B}", [])
            case .up: return (UInt16(kVK_UpArrow), fn(NSUpArrowFunctionKey), fn(NSUpArrowFunctionKey), arrows)
            case .down: return (UInt16(kVK_DownArrow), fn(NSDownArrowFunctionKey), fn(NSDownArrowFunctionKey), arrows)
            case .left: return (UInt16(kVK_LeftArrow), fn(NSLeftArrowFunctionKey), fn(NSLeftArrowFunctionKey), arrows)
            case .right: return (UInt16(kVK_RightArrow), fn(NSRightArrowFunctionKey), fn(NSRightArrowFunctionKey), arrows)
            case .home: return (UInt16(kVK_Home), fn(NSHomeFunctionKey), fn(NSHomeFunctionKey), .function)
            case .end: return (UInt16(kVK_End), fn(NSEndFunctionKey), fn(NSEndFunctionKey), .function)
            case .pageUp: return (UInt16(kVK_PageUp), fn(NSPageUpFunctionKey), fn(NSPageUpFunctionKey), .function)
            case .pageDown: return (UInt16(kVK_PageDown), fn(NSPageDownFunctionKey), fn(NSPageDownFunctionKey), .function)
            case .insert: return (UInt16(kVK_Help), fn(NSInsertFunctionKey), fn(NSInsertFunctionKey), .function)
            case .forwardDelete: return (UInt16(kVK_ForwardDelete), fn(NSDeleteFunctionKey), fn(NSDeleteFunctionKey), .function)
            case .function(let n):
                let codes = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
                guard (1...12).contains(n) else { return nil }
                let s = fn(NSF1FunctionKey + n - 1)
                return (UInt16(codes[n - 1]), s, s, .function)
            case .text: return nil
            }
        case .character(let c):
            guard let code = usKeyCodes[c] else { return nil }
            let shifted = shift ? (usShifted[c] ?? c.uppercased()) : c
            var chars = shifted
            if control, let byte = KeyEncoder.controlByte(for: c) {
                chars = String(Character(Unicode.Scalar(byte)))
            }
            return (code, chars, shifted, [])
        }
    }

    private static let usKeyCodes: [String: UInt16] = {
        var m: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma,
            ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave, " ": kVK_Space,
        ]
        // Shifted symbols map to their key (shift+1 is written "!" too).
        for (base, shifted) in usShifted { m[shifted] = m[base] }
        return m.mapValues { UInt16($0) }
    }()

    private static let usShifted: [String: String] = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
        "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|", ";": ":", "'": "\"", ",": "<", ".": ">", "/": "?", "`": "~",
    ]
}
