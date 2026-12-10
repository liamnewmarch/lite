import Foundation

/// xterm's **modifyOtherKeys**: a program asks for modified keys that legacy encoding
/// can't express (Shift-Enter, Ctrl-Enter, Ctrl-Shift-A…) to be sent as
/// `CSI 27 ; mod ; code ~`. tmux asks for it this way (`ESC[>4;2m` with the `extkeys`
/// terminal feature), never with the kitty protocol, so it's how Shift-Enter reaches
/// Claude Code inside tmux.
///
/// SwiftTerm parses `CSI > 4 ; v m` but ignores it, and has no hook for it, so this scans
/// the program's output for the few sequences that matter before SwiftTerm sees it (it
/// sees everything unchanged).
public struct ModifyOtherKeysScanner: Sendable {
    /// 0 = off, 1 or 2 = the mode the program asked for.
    public private(set) var mode = 0

    private enum State: Sendable {
        case idle, esc, csi
        case gt          // ESC [ >
        case gt4         // ESC [ > 4
        case value(Int)  // ESC [ > 4 ; digits
        case query       // ESC [ ?
        case query4      // ESC [ ? 4
    }
    private var state = State.idle

    public init() {}

    /// Scans one chunk of output (sequences may be split across chunks). Returns the
    /// replies owed for `CSI ? 4 m` queries (`CSI > 4 ; mode m`), usually none.
    public mutating func scan(_ bytes: UnsafeRawBufferPointer) -> [UInt8] {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return [] }
        var reply: [UInt8] = []
        var i = 0
        let n = bytes.count
        while i < n {
            if case .idle = state {
                // Fast path: plain text has no ESC; jump straight to the next one.
                // In coloured output escapes are only a few bytes apart, where a plain loop beats
                // memchr's call; long runs of text go to memchr (vectorised).
                let p = base.assumingMemoryBound(to: UInt8.self)
                let near = min(n, i + 16)
                while i < near && p[i] != 0x1B { i += 1 }
                if i == near {
                    guard i < n, let hit = memchr(base + i, 0x1B, n - i) else { return reply }
                    i = base.distance(to: UnsafeRawPointer(hit))
                }
                i += 1
                // Most escapes are colours and cursor moves (`ESC [` then a digit or `;`):
                // skip those without going through the state machine.
                if i + 1 < n, p[i] == 0x5B, p[i + 1] != 0x3E, p[i + 1] != 0x3F, p[i + 1] != 0x1B {
                    i += 2
                    continue
                }
                state = .esc
                continue
            }
            let b = bytes[i]
            i += 1
            if b == 0x1B { state = .esc; continue }
            switch state {
            case .idle: break
            case .esc:
                if b == 0x5B { state = .csi }                  // [
                else { if b == 0x63 { mode = 0 }; state = .idle } // ESC c (RIS) resets it
            case .csi:
                state = b == 0x3E ? .gt : b == 0x3F ? .query : .idle // > or ?
            case .gt:
                state = b == 0x34 ? .gt4 : .idle               // 4
            case .gt4:
                switch b {
                case 0x6D, 0x6E: mode = 0; state = .idle       // CSI > 4 m (reset), CSI > 4 n (disable)
                case 0x3B: state = .value(0)                   // ;
                default: state = .idle
                }
            case .value(let v):
                if (0x30...0x39).contains(b) { state = .value(min(v * 10 + Int(b - 0x30), 99)) }
                else { if b == 0x6D { mode = min(v, 2) }; state = .idle } // CSI > 4 ; v m
            case .query:
                state = b == 0x34 ? .query4 : .idle
            case .query4:
                if b == 0x6D { reply += Array("\u{1B}[>4;\(mode)m".utf8) } // CSI ? 4 m
                state = .idle
            }
        }
        return reply
    }
}

extension KeyEncoder {
    /// The modifyOtherKeys encoding of a key, or nil when its legacy encoding should be used
    /// (the mode is off, the key isn't modified, or legacy already says it unambiguously).
    ///
    /// - scalar: the key's character with Shift applied ("A" for Ctrl-Shift-A); 13 Enter,
    ///   9 Tab, 127 Backspace, 27 Escape, 32 Space.
    /// - alt: Option acting as Alt/Meta (not Option composing a character).
    ///
    /// Mode 2 (tmux) encodes every modified key except Shift on a printable character (it
    /// types the character) and Shift-Tab (`CSI Z`). Mode 1 also leaves the well-known ones:
    /// Ctrl + a letter or `@[\]^_`/Space (control characters), and Alt or Shift + a printable
    /// character.
    public static func modifyOtherKeys(scalar: UInt32, shift: Bool, alt: Bool, ctrl: Bool, mode: Int) -> [UInt8]? {
        guard mode > 0, shift || alt || ctrl else { return nil }
        let printable = scalar > 32 && scalar != 127
        if printable && shift && !alt && !ctrl { return nil }
        if scalar == 9 && shift && !alt && !ctrl { return nil }
        if mode == 1 {
            let isLetter = (0x41...0x5A).contains(scalar) || (0x61...0x7A).contains(scalar)
            let controlChar = isLetter || "@[\\]^_ ".unicodeScalars.contains { $0.value == scalar }
            if ctrl && !shift && !alt && controlChar { return nil }
            if alt && !ctrl && printable { return nil }
        }
        let mod = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
        return Array("\u{1B}[27;\(mod);\(scalar)~".utf8)
    }
}
