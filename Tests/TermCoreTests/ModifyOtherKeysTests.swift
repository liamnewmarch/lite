import Foundation
import Synchronization
import Testing
@testable import TermCore

@Suite struct ModifyOtherKeysScannerTests {
    private func scan(_ chunks: [String], from start: ModifyOtherKeysScanner = .init()) -> (Int, String) {
        var s = start
        var reply: [UInt8] = []
        for c in chunks { reply += Array(c.utf8).withUnsafeBytes { s.scan($0) } }
        return (s.mode, String(decoding: reply, as: UTF8.self))
    }

    @Test func sequences() {
        #expect(scan(["\u{1B}[>4;2m"]).0 == 2)
        #expect(scan(["\u{1B}[>4;1m"]).0 == 1)
        #expect(scan(["\u{1B}[>4;3m"]).0 == 2)          // anything above 2 acts as 2
        #expect(scan(["\u{1B}[>4;2m", "\u{1B}[>4m"]).0 == 0)
        #expect(scan(["\u{1B}[>4;2m", "\u{1B}[>4;0m"]).0 == 0)
        #expect(scan(["\u{1B}[>4;2m", "\u{1B}[>4n"]).0 == 0)
        #expect(scan(["\u{1B}[>4;2m", "\u{1B}c"]).0 == 0) // RIS
        #expect(scan(["hello \u{1B}[1;31mred\u{1B}[0m \u{1B}[>4;2m more text"]).0 == 2)
        #expect(scan(["\u{1B}[\u{1B}[>4;2m"]).0 == 2)  // an escape right after ESC [ starts afresh
        #expect(scan(["\u{1B}\u{1B}[>4;1m"]).0 == 1)
    }

    @Test func lookalikes() {
        for s in ["\u{1B}[>4;2n", "\u{1B}[>5;2m", "\u{1B}[4;2m", "\u{1B}[>40m", "\u{1B}[>4;2", "\u{9B}>4;2m",
                  "\u{1B}]>4;2m", "\u{1B}[>4;\u{1B}[2m"] {
            #expect(scan([s]).0 == 0, "\(s.debugDescription)")
        }
    }

    @Test func splitAtEveryByte() {
        let bytes = Array("ab\u{1B}[>4;2mcd".utf8)
        for cut in 0...bytes.count {
            var s = ModifyOtherKeysScanner()
            _ = Array(bytes[..<cut]).withUnsafeBytes { s.scan($0) }
            _ = Array(bytes[cut...]).withUnsafeBytes { s.scan($0) }
            #expect(s.mode == 2, "cut at \(cut)")
        }
    }

    @Test func query() {
        #expect(scan(["\u{1B}[?4m"]).1 == "\u{1B}[>4;0m")
        #expect(scan(["\u{1B}[>4;2m\u{1B}[?4m"]).1 == "\u{1B}[>4;2m")
    }

    @Test func plainTextFastPath() {
        let text = String(repeating: "plain text without escapes ", count: 40_000)
        #expect(scan([text]).0 == 0)
    }
}

@Suite struct ModifyOtherKeysEncoderTests {
    private func enc(_ s: UInt32, shift: Bool = false, alt: Bool = false, ctrl: Bool = false, mode: Int = 2) -> String? {
        KeyEncoder.modifyOtherKeys(scalar: s, shift: shift, alt: alt, ctrl: ctrl, mode: mode)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func modeTwo() {
        #expect(enc(13, shift: true) == "\u{1B}[27;2;13~")
        #expect(enc(13, ctrl: true) == "\u{1B}[27;5;13~")
        #expect(enc(13, alt: true) == "\u{1B}[27;3;13~")
        #expect(enc(65, shift: true, ctrl: true) == "\u{1B}[27;6;65~")
        #expect(enc(49, ctrl: true) == "\u{1B}[27;5;49~")
        #expect(enc(97, ctrl: true) == "\u{1B}[27;5;97~")
        #expect(enc(97, alt: true) == "\u{1B}[27;3;97~")
        #expect(enc(32, shift: true) == "\u{1B}[27;2;32~")
        #expect(enc(127, shift: true) == "\u{1B}[27;2;127~")
        #expect(enc(9, ctrl: true) == "\u{1B}[27;5;9~")
        #expect(enc(65, shift: true) == nil)  // Shift on a printable character types it
        #expect(enc(9, shift: true) == nil)   // Shift-Tab stays CSI Z
        #expect(enc(13) == nil)
    }

    @Test func modeOne() {
        #expect(enc(97, ctrl: true, mode: 1) == nil)   // Ctrl-a is ^A
        #expect(enc(91, ctrl: true, mode: 1) == nil)   // Ctrl-[ is ESC
        #expect(enc(32, ctrl: true, mode: 1) == nil)   // Ctrl-Space is NUL
        #expect(enc(97, alt: true, mode: 1) == nil)    // ESC a
        #expect(enc(13, shift: true, mode: 1) == "\u{1B}[27;2;13~")
        #expect(enc(65, shift: true, ctrl: true, mode: 1) == "\u{1B}[27;6;65~")
        #expect(enc(49, ctrl: true, mode: 1) == "\u{1B}[27;5;49~")
    }

    @Test func off() {
        #expect(enc(13, shift: true, mode: 0) == nil)
    }

    @Test func keyBindings() {
        let shiftEnter = KeyBinding.parse(trigger: "cmd+enter", action: "key:shift+enter")
        guard case .success(let b) = shiftEnter else { Issue.record("parse failed"); return }
        var modes = TerminalModes()
        #expect(b.bytes(modes: modes) == [0x0D])
        modes.modifyOtherKeys = 2
        #expect(b.bytes(modes: modes) == Array("\u{1B}[27;2;13~".utf8))
        modes.kittyKeyboardFlags = 1 // kitty wins (the view asks the engine for the kitty form first)
        #expect(b.bytes(modes: modes) != Array("\u{1B}[27;2;13~".utf8))
    }
}

@Suite struct ModifyOtherKeysEngineTests {
    private func feed(_ e: SwiftTermEngine, _ s: String) { Array(s.utf8).withUnsafeBytes { e.feed($0) } }

    @Test func modeAndReply() {
        let replies = Mutex<[UInt8]>([])
        var events = TerminalEngineEvents()
        events.reply = { b in replies.withLock { $0 += b } }
        let e = SwiftTermEngine(cols: 20, rows: 3, events: events)
        feed(e, "\u{1B}[4mX\u{1B}[0m\u{1B}[>4;2m")
        #expect(e.modes.modifyOtherKeys == 2)
        var g = GridSnapshot(cols: 0, rows: 0)
        e.snapshot(into: &g)
        #expect(g[0, 0].attrs.contains(.underline)) // SwiftTerm still sees everything
        feed(e, "\u{1B}[?4m")
        #expect(replies.withLock { String(decoding: $0, as: UTF8.self) }.contains("\u{1B}[>4;2m"))
        feed(e, "\u{1B}[>4m")
        #expect(e.modes.modifyOtherKeys == 0)
    }
}
