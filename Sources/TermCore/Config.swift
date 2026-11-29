import Foundation
import TOML

/// Which Option key(s) act as Meta (send ESC-prefixed keys) instead of composing
/// characters like é or ∑.
public enum OptionAsMeta: String, Sendable, CaseIterable { case none, left, right, both }

/// Space between the window edges and the text: a fixed size, or relative to the font size.
public enum WindowPadding: Sendable, Equatable {
    case points(Double)
    /// Multiples of `font-size`, like CSS `em`.
    case em(Double)

    public func points(fontSize: Double) -> Double {
        switch self {
        case .points(let p): p
        case .em(let e): e * fontSize
        }
    }
}

/// One profile's settings. Read from `~/.config/lite/config.toml` (or
/// `$XDG_CONFIG_HOME/lite/config.toml`), TOML 1.1, by `ConfigFile.parse`: the top
/// level is the default profile, and each `[[profiles]]` table overrides it.
public struct Config: Sendable, Equatable {
    /// `profile`: this profile's name ("Default" for the top level unless renamed).
    public var profileName = "Default"
    /// nil = the system monospaced font (SF Mono).
    public var fontFamily: String?
    public var fontSize: Double = 13
    public var palette: Palette = .default
    public var optionAsMeta: OptionAsMeta = .none
    public var scrollbackLimit = 10_000
    public var cursorStyle: CursorState.Style = .block
    public var cursorBlink = false
    public var quitAfterLastWindowClosed = false
    /// nil = a narrow default (a few points; see TerminalView).
    public var windowPadding: WindowPadding?
    /// `command`: the program to run in new tabs instead of the login shell, as argv
    /// (an absolute path, then arguments). Run directly, not through a shell.
    public var command: [String]?
    /// Size of new windows in cells (`window-width` columns, `window-height` rows);
    /// nil = the default window size.
    public var windowWidth: Int?
    public var windowHeight: Int?
    /// `window-maximize`: new windows fill the screen (not full screen mode).
    public var windowMaximize = false
    /// `inherit-working-directory`: new tabs/windows start in the focused tab's directory
    /// instead of home. Off by default.
    public var inheritWorkingDirectory = false
    /// `control-socket`: listen for `lite` commands (open tabs, type, read the screen).
    /// Off by default: sending keys to a shell runs commands.
    public var controlSocket = false
    /// `[keybind]` entries; a profile's come after the default's (a later binding for the same shortcut wins).
    public var keyBindings: [KeyBinding] = []

    /// `windowPadding` in points, or nil for the default.
    public var windowPaddingPoints: Double? { windowPadding?.points(fontSize: fontSize) }

    public init() {}

    public struct Diagnostic: Sendable, Equatable, CustomStringConvertible {
        public var line: Int
        public var message: String
        public init(line: Int, message: String) { self.line = line; self.message = message }
        /// `line` 0 means the problem isn't tied to a line (e.g. a font that isn't installed).
        public var description: String { line > 0 ? "line \(line): \(message)" : message }
    }

    // MARK: - Location

    public static func directory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg).appendingPathComponent("lite", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/lite", isDirectory: true)
    }

    public static var fileURL: URL { directory().appendingPathComponent("config.toml") }

    /// The default profile of the config file (see `ConfigFile.load` for all of them).
    public static func load(from url: URL = fileURL) -> (Config, [Diagnostic]) {
        let (file, diagnostics) = ConfigFile.load(from: url)
        return (file.defaultProfile, diagnostics)
    }

    // MARK: - Settings

    /// Keys that configure the whole app rather than a tab: top level only.
    static let appWideKeys: Set<String> = ["quit-after-last-window-closed", "control-socket"]

    /// Applies one TOML table of settings (the top level, or a `[[profiles]]` entry) on
    /// top of `self`. Problems are reported with `context` ("" or `[[profiles]] "Work": `);
    /// TOML has no line numbers past parsing, so they name the setting instead.
    mutating func apply(_ table: [String: TOMLValue], context: String, isProfile: Bool,
                        diagnostics: inout [Diagnostic]) {
        var ansi = Array(palette.indexed.prefix(16))
        var p = palette

        for key in table.keys.sorted() {
            let value = table[key]!
            func fail(_ message: String) { diagnostics.append(.init(line: 0, message: "\(context)`\(key)`: \(message)")) }
            func string() -> String? {
                if case .string(let s) = value { return s }
                fail("expected a string, e.g. \(key) = '…'"); return nil
            }
            func number() -> Double? {
                switch value {
                case .integer(let n): return Double(n)
                case .float(let d): return d
                default: fail("expected a number"); return nil
                }
            }
            func integer() -> Int? {
                if case .integer(let n) = value { return Int(n) }
                fail("expected a whole number"); return nil
            }
            func bool() -> Bool? {
                if case .boolean(let b) = value { return b }
                fail("expected true or false"); return nil
            }
            func color(_ v: TOMLValue, _ what: String) -> RGB? {
                guard case .string(let s) = v, let c = Config.parseColor(s) else {
                    fail("\(what)expected a colour like '#rrggbb'"); return nil
                }
                return c
            }

            if isProfile, Config.appWideKeys.contains(key) {
                fail("applies to the whole app, so it can only be set at the top level"); continue
            }
            switch key {
            case "profile":
                if let s = string() {
                    if s.trimmingCharacters(in: .whitespaces).isEmpty { fail("the name can't be empty") }
                    else { profileName = s }
                }
            case "font-family":
                if let s = string() { fontFamily = s.isEmpty ? nil : s }
            case "font-size":
                if let n = number() {
                    if (4...200).contains(n) { fontSize = n } else { fail("expected a number between 4 and 200") }
                }
            case "background": if let c = color(value, "") { p.background = c }
            case "foreground": if let c = color(value, "") { p.foreground = c }
            case "cursor-color": if let c = color(value, "") { p.cursor = c }
            case "cursor-text": if let c = color(value, "") { p.cursorText = c }
            case "selection-background": if let c = color(value, "") { p.selectionBackground = c }
            case "selection-foreground":
                if case .string("") = value { p.selectionForeground = nil }
                else if let c = color(value, "") { p.selectionForeground = c }
            case "palette":
                // palette = { 0 = '#2a2a2e', 1 = '#e0616b', … } (0–15; only those given change)
                guard case .table(let entries) = value else {
                    fail("expected a table, e.g. palette = { 0 = '#2a2a2e', 1 = '#e0616b' }"); continue
                }
                for k in entries.keys.sorted() {
                    guard let n = Int(k), (0..<16).contains(n) else { fail("\"\(k)\" isn't a colour number from 0 to 15"); continue }
                    if let c = color(entries[k]!, "\(n): ") { ansi[n] = c }
                }
            case "option-as-meta":
                switch value {
                case .boolean(let b): optionAsMeta = b ? .both : .none
                case .string(let s) where OptionAsMeta(rawValue: s.lowercased()) != nil:
                    optionAsMeta = OptionAsMeta(rawValue: s.lowercased())!
                default: fail("expected 'none', 'left', 'right' or 'both'")
                }
            case "scrollback-limit":
                if let n = integer() {
                    if n >= 0 { scrollbackLimit = n } else { fail("expected a number of lines, 0 or more") }
                }
            case "cursor-style":
                switch value {
                case .string("block"): cursorStyle = .block
                case .string("bar"): cursorStyle = .bar
                case .string("underline"): cursorStyle = .underline
                default: fail("expected 'block', 'bar' or 'underline'")
                }
            case "cursor-blink":
                if let b = bool() { cursorBlink = b }
            case "quit-after-last-window-closed":
                if let b = bool() { quitAfterLastWindowClosed = b }
            case "control-socket":
                if let b = bool() { controlSocket = b }
            case "inherit-working-directory":
                if let b = bool() { inheritWorkingDirectory = b }
            case "command":
                // A command line ('/opt/homebrew/bin/fish -l') or argv (['/opt/homebrew/bin/fish', '-l']).
                var argv: [String]
                switch value {
                case .string(""): command = nil; continue
                case .string(let s):
                    guard let words = Config.splitCommand(s), !words.isEmpty else { fail("unbalanced quotes"); continue }
                    argv = words
                case .array(let items):
                    argv = items.compactMap { if case .string(let s) = $0 { s } else { nil } }
                    guard argv.count == items.count, !argv.isEmpty else { fail("expected a list of strings"); continue }
                default:
                    fail("expected a command line or a list of strings"); continue
                }
                if argv[0].hasPrefix("~/") {
                    argv[0] = FileManager.default.homeDirectoryForCurrentUser.path + argv[0].dropFirst(1)
                }
                guard argv[0].hasPrefix("/") else { fail("expected a full path, e.g. /opt/homebrew/bin/fish"); continue }
                guard FileManager.default.isExecutableFile(atPath: argv[0]) else {
                    fail("\(argv[0]) isn't an executable file (using your login shell)"); continue
                }
                command = argv
            case "window-width":
                if let n = integer() {
                    if (10...1000).contains(n) { windowWidth = n } else { fail("expected a number of columns between 10 and 1000") }
                }
            case "window-height":
                if let n = integer() {
                    if (2...500).contains(n) { windowHeight = n } else { fail("expected a number of rows between 2 and 500") }
                }
            case "window-maximize", "window-maximise":
                if let b = bool() { windowMaximize = b }
            case "window-padding":
                switch value {
                case .integer, .float:
                    let n = number()!
                    if (0...200).contains(n) { windowPadding = .points(n) } else { fail("expected 0–200 points") }
                case .string(let s) where s.lowercased().hasSuffix("em"):
                    if let e = Double(s.dropLast(2).trimmingCharacters(in: .whitespaces)), (0...10).contains(e) {
                        windowPadding = .em(e)
                    } else { fail("expected a multiple of font-size from 0em to 10em, e.g. '1em'") }
                default:
                    fail("expected points (e.g. 12) or a multiple of font-size (e.g. '1em')")
                }
            case "keybind":
                // [keybind] 'cmd+k' = 'key:ctrl+k' (a profile's table adds to or overrides the default's)
                guard case .table(let entries) = value else {
                    fail("expected a table, e.g. [keybind] then 'cmd+k' = 'key:ctrl+k'"); continue
                }
                for trigger in entries.keys.sorted() {
                    guard case .string(let action) = entries[trigger]! else { fail("\"\(trigger)\": expected an action string"); continue }
                    switch KeyBinding.parse(trigger: trigger, action: action) {
                    case .success(let b): keyBindings.append(b)
                    case .failure(let e): fail("\"\(trigger)\": \(e.message)")
                    }
                }
            default:
                fail("unknown setting")
            }
        }
        palette = Palette(foreground: p.foreground, background: p.background, cursor: p.cursor,
                          cursorText: p.cursorText, selectionBackground: p.selectionBackground,
                          selectionForeground: p.selectionForeground, ansi: ansi)
    }

    /// Splits a command line into words, like a shell without expansions: spaces
    /// separate words; 'single' and "double" quotes group them; backslash escapes the
    /// next character (outside single quotes). nil if a quote is left open.
    static func splitCommand(_ s: String) -> [String]? {
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote: Character?
        var it = s.makeIterator()
        while let c = it.next() {
            if let q = quote {
                if c == q { quote = nil }
                else if c == "\\" && q == "\"", let n = it.next() { word.append(n) }
                else { word.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c; inWord = true
            } else if c == "\\" {
                if let n = it.next() { word.append(n) }
                inWord = true
            } else if c == " " || c == "\t" {
                if inWord { words.append(word); word = ""; inWord = false }
            } else {
                word.append(c); inWord = true
            }
        }
        if quote != nil { return nil }
        if inWord { words.append(word) }
        return words
    }

    static func parseColor(_ s: String) -> RGB? {
        var hex = s.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        return RGB(hex: v)
    }

    // MARK: - Template

    /// Written by Settings… when no config file exists. Everything commented out = defaults.
    /// `schemaURL` is the running app's bundled schema.
    public static func template(schemaURL: String = ConfigSchema.defaultURL) -> String {
        "#:schema \(schemaURL)\n\n" + templateBody
    }

    private static let templateBody = #"""
    # Lite configuration (TOML 1.1). Changes apply as soon as you save.
    # The #:schema line above points at the JSON Schema inside Lite.app, for completion
    # and checking in editors (Helix: install the tombi language server).
    # Settings at the top level are the default profile; [[profiles]] at the end
    # of the file add more (Shell > New Tab with Profile).

    # Name of the default profile, shown in the profile menus.
    # profile = 'Default'

    # Font. Leave font-family unset for the system monospaced font (SF Mono).
    # font-family = 'Menlo'
    # font-size = 13

    # Colours (#rrggbb).
    # background = '#000000'
    # foreground = '#d8d8dc'
    # cursor-color = '#e8e8ec'
    # cursor-text = '#000000'
    # selection-background = '#3e4a63'
    # selection-foreground = ''

    # The 16 ANSI colours (0–7 normal, 8–15 bright). Set only the ones to change.
    # palette = {
    #   0 = '#2a2a2e', 1 = '#e0616b', 2 = '#8fc97a', 3 = '#e6c36b',
    #   4 = '#6aa6e8', 5 = '#c58ae0', 6 = '#5fc6c9', 7 = '#c8c8cc',
    #   8 = '#5c5c63', 9 = '#ff7a84', 10 = '#a8dc93', 11 = '#f2d688',
    #   12 = '#8cbcf2', 13 = '#d6a6ee', 14 = '#7fdadd', 15 = '#f4f4f6',
    # }

    # Space around the text, on all four sides: points (e.g. 12), or a multiple of
    # font-size (e.g. '1em', which follows font-size). Unset = a narrow default.
    # window-padding = '1em'

    # Cursor: 'block', 'bar' or 'underline'. Programs can still change it.
    # cursor-style = 'block'
    # cursor-blink = false

    # Option key as Meta (sends ESC+key, for shell/emacs shortcuts) instead of
    # typing special characters: 'none', 'left', 'right' or 'both'.
    # option-as-meta = 'none'

    # Lines of scrollback per tab (applies to new tabs).
    # scrollback-limit = 10000

    # Size of new windows, in columns and rows of text (unset = 800×500 points).
    # Or fill the screen with window-maximize (not full screen mode).
    # window-width = 100
    # window-height = 30
    # window-maximize = false

    # Start new tabs and windows in the focused tab's directory, instead of your
    # home directory. (Per profile: the new tab's profile decides.)
    # inherit-working-directory = false

    # Program to run in new tabs instead of your login shell: a full path, then any
    # arguments, as a command line or a list. It's run directly, not through a shell,
    # so add -l yourself if you want a login shell.
    # command = '/opt/homebrew/bin/fish -l'

    # Let the `lite` command (and agents using it) control Lite: open tabs, type into
    # them, read the screen, take screenshots. Typing into a shell runs commands, so
    # it's off by default. The socket is private to your user account. Top level only.
    # control-socket = false

    # Quit Lite when its last window closes (default: keep running, like most Mac
    # apps). Top level only.
    # quit-after-last-window-closed = false

    # Key bindings: 'shortcut' = 'action'. The action is key:… to send a key
    # combination (cmd can't be sent), or text:… to send text, with \e, \xNN, \n,
    # \r, \t escapes. Bindings take priority over menu shortcuts (cmd+a below
    # replaces Select All). Key names: a–z, 0–9, symbols, up, down, left, right,
    # home, end, pageup, pagedown, enter, tab, escape, backspace, delete, space,
    # plus, equal, f1–f12. Keep [keybind] after the top-level settings: everything
    # below a [table] header belongs to it.
    # [keybind]
    # 'cmd+a' = 'key:ctrl+a'
    # 'cmd+k' = 'key:ctrl+k'
    # 'cmd+left' = 'text:\x01'

    # Profiles: each starts from the settings above and changes only what it sets
    # (palette and keybind change entry by entry). Each needs a name.
    # [[profiles]]
    # profile = 'Work'
    # background = '#0b1020'
    # palette = { 4 = '#4f8cff' }
    # command = '/opt/homebrew/bin/fish -l'

    """#
}

/// The whole config file: the default profile (top level) and the `[[profiles]]`.
public struct ConfigFile: Sendable, Equatable {
    public var defaultProfile = Config()
    /// Fully resolved (each starts from the default profile), in file order.
    public var profiles: [Config] = []

    public init() {}

    /// The default profile followed by the others.
    public var allProfiles: [Config] { [defaultProfile] + profiles }

    /// The profile called `name`, or the default profile (nil, or no longer exists).
    public func profile(named name: String?) -> Config {
        guard let name else { return defaultProfile }
        return allProfiles.first { $0.profileName == name } ?? defaultProfile
    }

    /// Loads the config file. A missing file is not an error (defaults apply).
    public static func load(from url: URL = Config.fileURL) -> (ConfigFile, [Config.Diagnostic]) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return (ConfigFile(), []) }
        return parse(text)
    }

    /// Parses TOML. A syntax error rejects the whole file (defaults apply, with the
    /// error's line and column); other problems skip just that setting or profile.
    public static func parse(_ text: String) -> (ConfigFile, [Config.Diagnostic]) {
        var diagnostics: [Config.Diagnostic] = []
        var file = ConfigFile()
        let root: [String: TOMLValue]
        do {
            guard case .table(let table) = try TOMLDecoder().decode(TOMLValue.self, from: text) else {
                return (file, [.init(line: 0, message: "expected a TOML document")])
            }
            root = table
        } catch let TOMLDecodingError.invalidSyntax(line, column, message) {
            return (file, [.init(line: line, message: "column \(column): \(message)")])
        } catch {
            return (file, [.init(line: 0, message: "\(error)")])
        }

        var top = root
        let profileTables = top.removeValue(forKey: "profiles")
        file.defaultProfile.apply(top, context: "", isProfile: false, diagnostics: &diagnostics)

        guard let profileTables else { return (file, diagnostics) }
        guard case .array(let entries) = profileTables else {
            diagnostics.append(.init(line: 0, message: "`profiles`: expected [[profiles]] tables"))
            return (file, diagnostics)
        }
        var names: Set<String> = [file.defaultProfile.profileName]
        for (i, entry) in entries.enumerated() {
            guard case .table(var table) = entry else {
                diagnostics.append(.init(line: 0, message: "[[profiles]] #\(i + 1): expected a table"))
                continue
            }
            guard case .string(let name)? = table.removeValue(forKey: "profile"),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                diagnostics.append(.init(line: 0, message: "[[profiles]] #\(i + 1): needs a name, e.g. profile = 'Work' (skipped)"))
                continue
            }
            guard names.insert(name).inserted else {
                diagnostics.append(.init(line: 0, message: "[[profiles]] \"\(name)\": another profile has this name (skipped)"))
                continue
            }
            var profile = file.defaultProfile
            profile.profileName = name
            profile.apply(table, context: "[[profiles]] \"\(name)\": ", isProfile: true, diagnostics: &diagnostics)
            file.profiles.append(profile)
        }
        return (file, diagnostics)
    }
}
