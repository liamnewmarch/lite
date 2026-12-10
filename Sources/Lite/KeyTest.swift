import AppKit
import TermCore
import TermRender

/// `Lite --key-test`: prints the bytes each of a set of keys sends, through the real
/// `TerminalView` keyboard path (key bindings, SwiftTerm's keyboard router, the text
/// input system), first with legacy keys and then with the kitty keyboard protocol
/// enabled the way a program enables it (`CSI > flags u`). For checking keyboard
/// behaviour without being able to type into the app.
@MainActor
enum KeyTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--key-test") else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        do {
            // Your config (key bindings, option-as-meta…), unless --no-config.
            let config = CommandLine.arguments.contains("--no-config") ? Config() : Config.load().0
            let renderer = TerminalRenderer(context: try RenderContext.shared(), font: config.makeFont().0,
                                            scale: 2, palette: config.palette)
            let view = TerminalView(renderer: renderer)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = view
            window.makeFirstResponder(view)
            // A placeholder program: only its terminal's modes matter here.
            let session = try TerminalSession(command: .program(["/bin/sleep", "60"]),
                                              size: .init(cols: 80, rows: 24, pixelWidth: 0, pixelHeight: 0),
                                              handlers: TerminalSession.Handlers())
            view.session = session
            view.keyBindings = config.keyBindings
            view.optionAsMeta = config.optionAsMeta
            var sent: [UInt8] = []
            view.sendObserver = { sent += $0 }

            func feed(_ s: String) { Array(s.utf8).withUnsafeBytes { session.engine.feed($0) } }
            func run(_ title: String) {
                print("== \(title)")
                for k in keys {
                    sent = []
                    view.keyDown(with: k.event)
                    let shown = sent.isEmpty ? "(nothing)" : sent.withUnsafeBytes { PTYDebug.escaped($0) }
                    print("  \(k.name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(shown)")
                }
            }

            run("legacy (no kitty flags)")
            feed("\u{1B}[>1u") // what Claude Code, fish, Helix… send: disambiguate
            run("kitty: disambiguate (CSI > 1 u)")
            feed("\u{1B}[<u\u{1B}[>31u")
            run("kitty: all flags (CSI > 31 u)")
            feed("\u{1B}[<u\u{1B}[>4;2m") // kitty off; what tmux sends with its `extkeys` feature
            run("modifyOtherKeys 2 (CSI > 4 ; 2 m, tmux extkeys)")
            feed("\u{1B}[>4;1m")
            run("modifyOtherKeys 1 (CSI > 4 ; 1 m)")
            session.terminate()
        } catch {
            print("key test failed: \(error)")
            exit(1)
        }
        exit(0)
    }

    private struct Key {
        var name: String
        var event: NSEvent
    }

    private static func key(_ name: String, _ code: UInt16, _ chars: String, _ ignoring: String? = nil,
                            _ flags: NSEvent.ModifierFlags = []) -> Key {
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                 windowNumber: 0, context: nil, characters: chars,
                                 charactersIgnoringModifiers: ignoring ?? chars, isARepeat: false, keyCode: code)!
        return Key(name: name, event: e)
    }

    private static func fn(_ scalar: Int) -> String { String(Character(Unicode.Scalar(scalar)!)) }

    private static let keys: [Key] = [
        key("a", 0, "a"),
        key("shift+a", 0, "A", "A", .shift),
        key("ctrl+c", 8, "\u{3}", "c", .control),
        key("ctrl+k", 40, "\u{B}", "k", .control),
        key("ctrl+l", 37, "\u{C}", "l", .control),
        key("ctrl+shift+a", 0, "\u{1}", "A", [.control, .shift]),
        key("ctrl+1", 18, "1", "1", .control),
        key("shift+space", 49, " ", " ", .shift),
        key("cmd+k", 40, "k", "k", .command),
        key("cmd+l", 37, "l", "l", .command),
        key("cmd+j", 38, "j", "j", .command),        // unbound: nothing (beeps)
        key("cmd+-", 27, "-", "-", .command),        // as when Decrease Size is disabled: nothing
        key("opt+b", 11, "∫", "b", .option),
        key("enter", 36, "\r"),
        key("shift+enter", 36, "\r", "\r", .shift),
        key("opt+enter", 36, "\r", "\r", .option),
        key("ctrl+enter", 36, "\r", "\r", .control),
        key("tab", 48, "\t"),
        key("shift+tab", 48, "\u{19}", "\u{19}", .shift),
        key("escape", 53, "\u{1B}"),
        key("backspace", 51, "\u{7F}"),
        key("opt+backspace", 51, "\u{7F}", "\u{7F}", .option),
        key("up", 126, fn(NSUpArrowFunctionKey), nil, [.function, .numericPad]),
        key("shift+up", 126, fn(NSUpArrowFunctionKey), nil, [.function, .numericPad, .shift]),
        key("opt+left", 123, fn(NSLeftArrowFunctionKey), nil, [.function, .numericPad, .option]),
        key("ctrl+left", 123, fn(NSLeftArrowFunctionKey), nil, [.function, .numericPad, .control]),
        key("home", 115, fn(NSHomeFunctionKey), nil, .function),
        key("fwd-delete", 117, fn(NSDeleteFunctionKey), nil, .function),
        key("f1", 122, fn(NSF1FunctionKey), nil, .function),
        key("f5", 96, fn(NSF5FunctionKey), nil, .function),
        key("pageup", 116, fn(NSPageUpFunctionKey), nil, .function),
    ]
}
