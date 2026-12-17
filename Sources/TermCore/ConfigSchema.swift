import Foundation
import TOML

/// A JSON Schema for `config.toml`, so editors complete and check settings: Helix and
/// others through a TOML language server (tombi, taplo) that reads the file's
/// `#:schema /Applications/Lite.app/Contents/Resources/config.schema.json` line. It ships
/// inside the app (`make` runs `lite config-schema` into the bundle before signing), so
/// it always matches that version of Lite and the config folder holds only your files.
///
/// `settings` is the single list of settings it's built from. Tests apply each
/// `example` through `Config.apply`, so the schema can't name a setting Lite doesn't
/// understand, and check the README documents every one.
public enum ConfigSchema {
    public struct Setting: Sendable {
        public var key: String
        public var description: String
        /// JSON Schema for the value.
        var schema: [String: JSON]
        /// A valid value (checked by the tests).
        public var example: TOMLValue
        /// Whole-app settings: top level only, not in `[[profiles]]`.
        public var appWide = false
        /// Whether `lite` can set it on the command line (see `ConfigOverrides`).
        public var override: Override = .none
    }

    /// How a setting can be overridden from the command line.
    public enum Override: Sendable, Equatable {
        /// Not at all (app-wide settings, `profile`, tables like `palette` and `keybind`).
        case none
        /// Per tab: `new-tab`, `new-window`, and `set-option` when `live` (an open tab can
        /// change it; others only apply when a tab opens).
        case tab(live: Bool)
        /// Window size: `new-window` only (a tab takes its window's size).
        case window
    }

    private static let color: [String: JSON] = [
        "type": "string", "pattern": "^#?[0-9a-fA-F]{6}$",
    ]

    private static func colorSetting(_ key: String, _ what: String, default d: String) -> Setting {
        Setting(key: key, description: "\(what) (#rrggbb). Default: '\(d)'.",
                schema: color.merging(["default": .string(d)]) { $1 }, example: .string(d), override: .tab(live: true))
    }

    /// A `[keybind]` action: `key:`/`text:` input, or a command (`LiteCommand`, lowercase).
    static let keybindPattern: String = {
        let simple = LiteCommand.all.filter { if case .newTab = $0 { false } else if case .newWindow = $0 { false } else { true } }
            .map(\.baseName)
        return "^((key|text):|(new-window|new-tab)(:.+)?$|select-tab:[1-8]$|(" + simple.joined(separator: "|") + ")$)"
    }()

    public static let settings: [Setting] = [
        Setting(key: "profile", description: "The profile's name, shown in Shell > New Tab/Window with Profile. At the top level it names the default profile (\"Default\" otherwise); each [[profiles]] entry needs one.",
                schema: ["type": "string", "minLength": 1], example: .string("Work")),
        Setting(key: "font-family", description: "Font family, e.g. 'Menlo'. Unset or '' = the system monospaced font (SF Mono).",
                schema: ["type": "string"], example: .string("Menlo"), override: .tab(live: true)),
        Setting(key: "font-size", description: "Font size in points (4–200). Default: 13.",
                schema: ["type": "number", "minimum": 4, "maximum": 200, "default": 13], example: .integer(13), override: .tab(live: true)),
        colorSetting("background", "Background colour", default: "#000000"),
        Setting(key: "background-opacity", description: "How solid the background is, from 0 (see-through) to 1 (solid, the default). Coloured cell backgrounds get it too (see background-opacity-cells). Text, the selection and find highlights stay solid.",
                schema: ["type": "number", "minimum": 0, "maximum": 1, "default": 1], example: .float(0.85), override: .tab(live: true)),
        Setting(key: "background-blur", description: "Blur what's behind a see-through background (background-opacity below 1). How much: background-blur-radius. Default: true (shows only once background-opacity is below 1).",
                schema: ["type": "boolean", "default": true], example: .boolean(false), override: .tab(live: true)),
        Setting(key: "background-blur-radius", description: "How much background-blur blurs, from 1 to 64 (the same scale as iTerm2 and kitty). Default: 20.",
                schema: ["type": "number", "minimum": 1, "maximum": 64, "default": 20], example: .integer(30), override: .tab(live: true)),
        Setting(key: "background-opacity-cells", description: "Apply background-opacity to coloured cell backgrounds too (e.g. tmux's status line, editors' colour schemes). Off: only the default background is see-through. Default: true.",
                schema: ["type": "boolean", "default": true], example: .boolean(false), override: .tab(live: true)),
        colorSetting("foreground", "Text colour", default: "#d8d8dc"),
        colorSetting("cursor-color", "Cursor colour", default: "#e8e8ec"),
        colorSetting("cursor-text", "Colour of text under a block cursor", default: "#000000"),
        colorSetting("selection-background", "Selection background colour", default: "#3e4a63"),
        Setting(key: "selection-foreground", description: "Selected text colour (#rrggbb), or '' to keep each cell's own colour (the default).",
                schema: ["type": "string", "pattern": "^(#?[0-9a-fA-F]{6})?$", "default": ""], example: .string(""), override: .tab(live: true)),
        Setting(key: "palette", description: "The 16 ANSI colours: 0–7 normal, 8–15 bright. Set only the ones to change, e.g. { 1 = '#e0616b' }. In a profile, entries change one by one.",
                schema: ["type": "object", "propertyNames": ["pattern": "^([0-9]|1[0-5])$"], "additionalProperties": .object(color)],
                example: .table(["1": .string("#e0616b")])),
        Setting(key: "option-as-meta", description: "Option key as Meta (sends ESC+key, for shell/emacs shortcuts) instead of typing special characters: 'none' (default), 'left', 'right' or 'both'.",
                schema: ["anyOf": [["enum": ["none", "left", "right", "both"]], ["type": "boolean"]], "default": "none"],
                example: .string("right"), override: .tab(live: true)),
        Setting(key: "clipboard-access", description: "Lets programs use the clipboard with OSC 52, e.g. tmux or Helix over ssh: 'write' (default) lets them copy to it, 'read-write' also lets them read it (any program in the tab, remote ones too, could read what you copied), 'none' neither.",
                schema: ["enum": ["write", "read-write", "none"], "default": "write"], example: .string("read-write"), override: .tab(live: true)),
        Setting(key: "notifications", description: "Show macOS notifications: for bells in tabs you're not looking at (see notify-on-bell), and when programs send them (OSC 9 and OSC 777). Off: bells only beep. Default: true.",
                schema: ["type": "boolean", "default": true], example: .boolean(false), override: .tab(live: true)),
        Setting(key: "notify-on-bell", description: "A bell in a tab you're not looking at shows a notification (and bounces the Dock icon once if Lite isn't active) instead of beeping. Off: bells only beep; programs' notifications still show. Default: true.",
                schema: ["type": "boolean", "default": true], example: .boolean(false), override: .tab(live: true)),
        Setting(key: "scrollback-limit", description: "Lines of scrollback per tab (applies to new tabs). Default: 10000.",
                schema: ["type": "integer", "minimum": 0, "default": 10000], example: .integer(10000), override: .tab(live: false)),
        Setting(key: "cursor-style", description: "Default cursor shape: 'block' (default), 'bar' or 'underline'. Programs can still change it.",
                schema: ["enum": ["block", "bar", "underline"], "default": "block"], example: .string("bar"), override: .tab(live: false)),
        Setting(key: "cursor-blink", description: "Blink the cursor by default. Programs can still change it. Default: false.",
                schema: ["type": "boolean", "default": false], example: .boolean(true), override: .tab(live: false)),
        Setting(key: "window-padding", description: "Space around the text on all four sides: points (0–200, e.g. 12) or a multiple of font-size (e.g. '1em', which follows font-size). Unset = a narrow default.",
                schema: ["anyOf": [["type": "number", "minimum": 0, "maximum": 200],
                                   ["type": "string", "pattern": "^[0-9]+(\\.[0-9]+)?em$"]]],
                example: .string("1em"), override: .tab(live: true)),
        Setting(key: "window-width", description: "Width of new windows in columns of text (10–1000). Unset = 800 points.",
                schema: ["type": "integer", "minimum": 10, "maximum": 1000], example: .integer(100), override: .window),
        Setting(key: "window-height", description: "Height of new windows in rows of text (2–500). Unset = 500 points.",
                schema: ["type": "integer", "minimum": 2, "maximum": 500], example: .integer(30), override: .window),
        Setting(key: "window-maximize", description: "New windows fill the screen (like double-clicking the title bar, not full screen mode). Default: false.",
                schema: ["type": "boolean", "default": false], example: .boolean(true), override: .window),
        Setting(key: "window-maximise", description: "Same as window-maximize.",
                schema: ["type": "boolean"], example: .boolean(false), override: .window),
        Setting(key: "inherit-working-directory", description: "Start new tabs and windows in the focused tab's directory instead of your home directory. Default: false. In a profile, the new tab's profile decides.",
                schema: ["type": "boolean", "default": false], example: .boolean(true), override: .tab(live: false)),
        Setting(key: "command", description: "Program to run in new tabs instead of your login shell: a full path then arguments, as a command line ('/opt/homebrew/bin/fish -l') or a list (['/opt/homebrew/bin/fish', '-l']). Run directly, not through a shell.",
                schema: ["anyOf": [["type": "string"], ["type": "array", "items": ["type": "string"], "minItems": 1]]],
                example: .array([.string("/bin/sh"), .string("-l")]), override: .tab(live: false)),
        Setting(key: "env", description: "Environment variables for the tab's program (the login shell or command): NAME = 'value'. ~ and $NAME / ${NAME} expand (from Lite's environment, e.g. PATH = '~/bin:$PATH'); $$ is a $. NAME = false removes a variable. In a profile, entries add to or replace the default's. Applies to new tabs.",
                schema: ["type": "object", "propertyNames": ["pattern": "^[A-Za-z_][A-Za-z0-9_]*$"],
                         "additionalProperties": ["anyOf": [["type": "string"], ["type": "number"], ["const": false]]]],
                example: .table(["EDITOR": .string("hx"), "PATH": .string("~/bin:$PATH"), "NODE_ENV": .boolean(false)]),
                override: .tab(live: false)),
        Setting(key: "keybind", description: "Key bindings: 'shortcut' = 'action'. Shortcuts are modifiers (cmd, ctrl, opt, shift) and a key, e.g. 'cmd+k'. Actions: 'key:ctrl+k' sends a key combination; 'text:…' sends text (\\e, \\xNN, \\n, \\r, \\t escapes). Anything else is a command: new-tab, new-tab:<profile>, new-window[:<profile>], close-tab, close-window, previous-tab, next-tab, select-tab:<1-8>, last-tab, increase-font-size, decrease-font-size, reset-font-size, copy, paste, select-all, clear, open-settings, reload-config, toggle-full-screen, toggle-debug-overlay, command-palette, quit. Bindings beat menu shortcuts. In a profile, entries add to or override the default's.",
                schema: ["type": "object", "additionalProperties": ["type": "string", "pattern": .string(keybindPattern)]],
                example: .table(["cmd+k": .string("key:ctrl+k")])),
        Setting(key: "control-socket", description: "Let the `lite` command (and agents using it) control Lite: open tabs, type into them, read the screen. Typing into a shell runs commands, so it's off by default. Top level only.",
                schema: ["type": "boolean", "default": false], example: .boolean(false), appWide: true),
        Setting(key: "quit-after-last-window-closed", description: "Quit Lite when its last window closes (default: keep running, like most Mac apps). Top level only.",
                schema: ["type": "boolean", "default": false], example: .boolean(false), appWide: true),
    ]

    /// The schema document.
    public static var document: JSON {
        func properties(appWide: Bool) -> [String: JSON] {
            var props: [String: JSON] = [:]
            for s in settings where appWide || !s.appWide {
                var schema = s.schema
                schema["description"] = .string(s.description)
                props[s.key] = .object(schema)
            }
            return props
        }
        var root = properties(appWide: true)
        root["profiles"] = [
            "description": "More profiles. Each starts from the top-level settings and changes only what it sets. Open one with Shell > New Tab/Window with Profile.",
            "type": "array",
            "items": [
                "type": "object",
                "properties": .object(properties(appWide: false)),
                "required": ["profile"],
                "additionalProperties": false,
            ],
        ]
        return [
            "$schema": "http://json-schema.org/draft-07/schema#",
            "title": "Lite configuration",
            "description": "~/.config/lite/config.toml. Top-level settings are the default profile.",
            // Tells tombi the file is TOML 1.1 (multi-line inline tables); its default is 1.0.
            "x-tombi-toml-version": "v1.1.0",
            "type": "object",
            "properties": .object(root),
            "additionalProperties": false,
        ]
    }

    /// The schema as JSON (stable key order, so the file only changes with Lite).
    public static var json: Data {
        let data = try! JSONSerialization.data(withJSONObject: document.foundationValue,
                                               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data + Data("\n".utf8)
    }

    /// Where an installed Lite keeps its schema (`make` writes it into the bundle).
    public static let defaultPath = "/Applications/Lite.app/Contents/Resources/config.schema.json"
}

/// A JSON value, written with literals (Sendable, unlike `[String: Any]`).
public enum JSON: Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
                  ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    case string(String), number(Double), bool(Bool), array([JSON]), object([String: JSON])

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
    }

    /// For JSONSerialization. Whole numbers stay integers (`13`, not `13.0`).
    var foundationValue: Any {
        switch self {
        case .string(let s): s
        case .number(let n): n == n.rounded() && abs(n) < 1e15 ? Int(n) as Any : n
        case .bool(let b): b
        case .array(let a): a.map(\.foundationValue)
        case .object(let o): o.mapValues(\.foundationValue)
        }
    }
}
