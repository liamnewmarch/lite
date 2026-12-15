import Foundation

/// Lite's own commands, by name: what a `[keybind]` action without `key:`/`text:` runs
/// (`'cmd+shift+t' = 'new-tab:Work'`), and later what the command palette lists.
///
/// A name, optionally followed by `:argument` (split at the first colon, so a profile
/// name can contain colons). Names are case-insensitive; arguments aren't.
public enum LiteCommand: Sendable, Equatable, Hashable {
    /// nil = the default profile.
    case newWindow(profile: String?)
    case newTab(profile: String?)
    case closeTab, closeWindow
    case previousTab, nextTab
    /// 1…8.
    case selectTab(Int)
    case lastTab
    case increaseFontSize, decreaseFontSize, resetFontSize
    case copy, paste, selectAll
    /// Clears the scrollback and the screen, keeping the cursor's line (at the top).
    case clear
    /// Find in scrollback: open the find bar (or focus it), next/previous match, and fill
    /// the query from the selection.
    case find, findNext, findPrevious, useSelectionForFind
    case openSettings, reloadConfig
    case toggleFullScreen
    case toggleDebugOverlay
    /// Shows or hides the command palette (a searchable list of these commands).
    case commandPalette
    case quit

    /// The commands without arguments (and the bare forms of `new-window`/`new-tab`).
    public static let all: [LiteCommand] = [
        .newWindow(profile: nil), .newTab(profile: nil), .closeTab, .closeWindow,
        .previousTab, .nextTab, .lastTab,
        .increaseFontSize, .decreaseFontSize, .resetFontSize,
        .copy, .paste, .selectAll, .clear,
        .find, .findNext, .findPrevious, .useSelectionForFind,
        .openSettings, .reloadConfig, .toggleFullScreen, .toggleDebugOverlay, .commandPalette, .quit,
    ]

    private static let simple: [String: LiteCommand] = Dictionary(
        uniqueKeysWithValues: all.filter { !$0.takesArgument }.map { ($0.baseName, $0) })

    private var takesArgument: Bool {
        switch self {
        case .newWindow, .newTab, .selectTab: true
        default: false
        }
    }

    /// The name without its argument.
    public var baseName: String {
        switch self {
        case .newWindow: "new-window"
        case .newTab: "new-tab"
        case .closeTab: "close-tab"
        case .closeWindow: "close-window"
        case .previousTab: "previous-tab"
        case .nextTab: "next-tab"
        case .selectTab: "select-tab"
        case .lastTab: "last-tab"
        case .increaseFontSize: "increase-font-size"
        case .decreaseFontSize: "decrease-font-size"
        case .resetFontSize: "reset-font-size"
        case .copy: "copy"
        case .paste: "paste"
        case .selectAll: "select-all"
        case .clear: "clear"
        case .find: "find"
        case .findNext: "find-next"
        case .findPrevious: "find-previous"
        case .useSelectionForFind: "use-selection-for-find"
        case .openSettings: "open-settings"
        case .reloadConfig: "reload-config"
        case .toggleFullScreen: "toggle-full-screen"
        case .toggleDebugOverlay: "toggle-debug-overlay"
        case .commandPalette: "command-palette"
        case .quit: "quit"
        }
    }

    /// As written in the config; `parse(name)` gives the command back.
    public var name: String {
        switch self {
        case .newWindow(let p?), .newTab(let p?): "\(baseName):\(p)"
        case .selectTab(let n): "select-tab:\(n)"
        default: baseName
        }
    }

    /// For people (menus, the palette).
    public var title: String {
        switch self {
        case .newWindow(let p): p.map { "New Window with Profile \($0)" } ?? "New Window"
        case .newTab(let p): p.map { "New Tab with Profile \($0)" } ?? "New Tab"
        case .closeTab: "Close Tab"
        case .closeWindow: "Close Window"
        case .previousTab: "Show Previous Tab"
        case .nextTab: "Show Next Tab"
        case .selectTab(let n): "Tab \(n)"
        case .lastTab: "Last Tab"
        case .increaseFontSize: "Increase Size"
        case .decreaseFontSize: "Decrease Size"
        case .resetFontSize: "Reset Size"
        case .copy: "Copy"
        case .paste: "Paste"
        case .selectAll: "Select All"
        case .clear: "Clear"
        case .find: "Find…"
        case .findNext: "Find Next"
        case .findPrevious: "Find Previous"
        case .useSelectionForFind: "Use Selection for Find"
        case .openSettings: "Settings…"
        case .reloadConfig: "Reload Configuration"
        case .toggleFullScreen: "Enter Full Screen"
        case .toggleDebugOverlay: "Toggle Debug Overlay"
        case .commandPalette: "Command Palette…"
        case .quit: "Quit Lite"
        }
    }

    /// Parses `new-tab`, `new-tab:Work`, `select-tab:3`…
    public static func parse(_ text: String) -> Result<LiteCommand, KeyBinding.ParseError> {
        let text = text.trimmingCharacters(in: .whitespaces)
        let base: String, argument: String?
        if let colon = text.firstIndex(of: ":") {
            base = text[..<colon].lowercased()
            argument = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        } else {
            base = text.lowercased()
            argument = nil
        }
        switch base {
        case "new-window", "new-tab":
            if argument?.isEmpty == true {
                return .failure(.init("\"\(text)\": expected a profile name after the colon"))
            }
            return .success(base == "new-tab" ? .newTab(profile: argument) : .newWindow(profile: argument))
        case "select-tab":
            guard let argument else { return .failure(.init("select-tab needs a number, e.g. select-tab:1")) }
            guard let n = Int(argument), (1...8).contains(n) else {
                return .failure(.init("select-tab takes a number from 1 to 8 (last-tab for the last one), not \"\(argument)\""))
            }
            return .success(.selectTab(n))
        default:
            guard let command = simple[base] else {
                let hint = suggestion(for: base).map { "; did you mean \($0)?" } ?? ""
                return .failure(.init("unknown command \"\(text)\"\(hint)"))
            }
            if argument != nil { return .failure(.init("\(base) doesn't take an argument")) }
            return .success(command)
        }
    }

    /// The closest command name, if it's close enough to be a typo.
    static func suggestion(for word: String) -> String? {
        let names = all.map(\.baseName) + ["select-tab"]
        let best = names.map { ($0, editDistance($0, word)) }.min { $0.1 < $1.1 }
        guard let best, best.1 <= max(2, word.count / 4) else { return nil }
        return best.0
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var prev = row[0]
            row[0] = i
            for j in stride(from: 1, through: b.count, by: 1) {
                let cur = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                prev = cur
            }
        }
        return a.isEmpty ? b.count : row[b.count]
    }
}
