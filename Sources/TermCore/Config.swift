import Foundation
import TOML

/// Which Option key(s) act as Meta (send ESC-prefixed keys) instead of composing
/// characters like é or ∑.
public enum OptionAsMeta: String, Sendable, CaseIterable { case none, left, right, both }

/// What programs may do with the clipboard through OSC 52 (e.g. tmux or Helix over ssh).
public enum ClipboardAccess: String, Sendable, CaseIterable { case write, readWrite = "read-write", none }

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
    /// `background-opacity`: 0 (clear) … 1 (solid). Coloured cell backgrounds too, unless
    /// `backgroundOpacityCells` is off.
    public var backgroundOpacity: Double = 1
    /// `background-blur`: blur what's behind a see-through window.
    public var backgroundBlur = true
    /// `background-blur-radius`: how much (1–64; the window server's units, as in iTerm2 and kitty).
    public var backgroundBlurRadius: Double = 20
    /// `background-opacity-cells`: coloured cell backgrounds get the opacity too.
    public var backgroundOpacityCells = true
    public var optionAsMeta: OptionAsMeta = .none
    /// `clipboard-access`: OSC 52 copies are allowed, reads only with `.readWrite`.
    public var clipboardAccess: ClipboardAccess = .write
    /// `notifications`: post macOS notifications for bells (see `notifyOnBell`) and OSC 9/777.
    public var notifications = true
    /// `notify-on-bell`: a bell in a tab you're not looking at posts a notification (else it only beeps).
    public var notifyOnBell = true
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
    /// `[env]`: environment variables for the tab's program, as written (expanded when the
    /// tab starts: `ShellCommand.applying`). A profile's entries add to or replace the default's.
    public var env: [String: EnvValue] = [:]

    /// An `[env]` entry: a value (`'text'`, or a number written as text), or `false` to
    /// remove the variable.
    public enum EnvValue: Sendable, Equatable {
        case set(String)
        case unset
    }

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
            case "background-opacity":
                if let n = number() {
                    if (0...1).contains(n) { backgroundOpacity = n } else { fail("expected a number from 0 to 1") }
                }
            case "background-blur":
                if let b = bool() { backgroundBlur = b }
            case "background-blur-radius":
                if let n = number() {
                    if (1...64).contains(n) { backgroundBlurRadius = n } else { fail("expected a number from 1 to 64") }
                }
            case "background-opacity-cells":
                if let b = bool() { backgroundOpacityCells = b }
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
            case "clipboard-access":
                if case .string(let s) = value, let a = ClipboardAccess(rawValue: s.lowercased()) { clipboardAccess = a }
                else { fail("expected 'write', 'read-write' or 'none'") }
            case "notifications":
                if let b = bool() { notifications = b }
            case "notify-on-bell":
                if let b = bool() { notifyOnBell = b }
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
            case "env":
                // [env] NAME = 'value' (a number is its text; false removes the variable)
                guard case .table(let entries) = value else {
                    fail("expected a table, e.g. [env] then EDITOR = 'hx'"); continue
                }
                for name in entries.keys.sorted() {
                    guard name.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil else {
                        fail("\"\(name)\" isn't a valid variable name (letters, digits and _, not starting with a digit)"); continue
                    }
                    let text: String
                    switch entries[name]! {
                    case .string(let s): text = s
                    case .integer(let n): text = String(n)
                    case .float(let d): text = d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
                    case .boolean(false): env[name] = .unset; continue
                    default: fail("\"\(name)\": expected text, or false to remove it"); continue
                    }
                    guard !text.contains("\0") else { fail("\"\(name)\": can't contain a NUL character"); continue }
                    env[name] = .set(text)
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

    /// Written by Settings… when no config file exists: just the schema (for completion
    /// and checking in editors) and a link to the settings in the README.
    /// `schemaPath` is the running app's bundled schema.
    public static func template(schemaPath: String = ConfigSchema.defaultPath) -> String {
        "# Lite config reference \(documentationURL)\n#\n#:schema \(schemaPath)\n\n"
    }

    /// The settings reference (README).
    public static let documentationURL = "https://github.com/liamnewmarch/lite#config"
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

        guard let profileTables else {
            file.checkCommandProfiles(&diagnostics)
            return (file, diagnostics)
        }
        guard case .array(let entries) = profileTables else {
            diagnostics.append(.init(line: 0, message: "`profiles`: expected [[profiles]] tables"))
            file.checkCommandProfiles(&diagnostics)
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
        file.checkCommandProfiles(&diagnostics)
        return (file, diagnostics)
    }

    /// `new-tab:<profile>` / `new-window:<profile>` bindings must name a profile (checked once
    /// they're all read): unknown names are reported and the binding skipped; the default
    /// profile's name becomes nil (the same as the bare command). Profiles start with the
    /// default's bindings, so each problem is reported once, where it was written.
    mutating func checkCommandProfiles(_ diagnostics: inout [Config.Diagnostic]) {
        let names = Set(allProfiles.map(\.profileName))
        let defaultName = defaultProfile.profileName
        let inherited = defaultProfile.keyBindings
        func check(_ config: inout Config, context: String, inherited: [KeyBinding]) {
            config.keyBindings = config.keyBindings.compactMap { binding in
                guard case .command(let command) = binding.action else { return binding }
                let profile: String?, make: (String?) -> LiteCommand
                switch command {
                case .newTab(let p): (profile, make) = (p, { .newTab(profile: $0) })
                case .newWindow(let p): (profile, make) = (p, { .newWindow(profile: $0) })
                default: return binding
                }
                guard let profile else { return binding }
                if profile == defaultName { return KeyBinding(trigger: binding.trigger, action: .command(make(nil))) }
                if names.contains(profile) { return binding }
                if !inherited.contains(binding) {
                    diagnostics.append(.init(line: 0, message: "\(context)`keybind`: \"\(command.name)\": there's no profile named \"\(profile)\" (skipped)"))
                }
                return nil
            }
        }
        check(&defaultProfile, context: "", inherited: [])
        for i in profiles.indices {
            check(&profiles[i], context: "[[profiles]] \"\(profiles[i].profileName)\": ", inherited: inherited)
        }
    }
}
