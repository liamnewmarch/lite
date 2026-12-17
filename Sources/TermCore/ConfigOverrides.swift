import Foundation
import TOML

/// Settings given on the command line (`lite new-tab --font-size 15`, `set-option`): the
/// top layer of a tab's settings, above its profile, the default profile and the built-in
/// defaults. Applied with the same `Config.apply` as a `[[profiles]]` table, so the
/// checks and messages are the same. A tab keeps them across config reloads.
///
/// Which settings are allowed comes from `ConfigSchema.settings` (`Setting.override`).
public enum ConfigOverrides {
    /// Where the overrides come from: each allows a different set of settings.
    public enum Use: Sendable {
        case newTab, newWindow, setOption

        var name: String {
            switch self {
            case .newTab: "new-tab"
            case .newWindow: "new-window"
            case .setOption: "set-option"
            }
        }
    }

    /// The settings `use` accepts, in schema order.
    public static func keys(for use: Use) -> [String] {
        ConfigSchema.settings.compactMap { s in allows(s, use) ? s.key : nil }
    }

    /// Every setting the command line can name (for `get-option`).
    public static var allKeys: [String] {
        ConfigSchema.settings.compactMap { $0.override == .none ? nil : $0.key }
    }

    private static func allows(_ s: ConfigSchema.Setting, _ use: Use) -> Bool {
        switch (s.override, use) {
        case (.none, _): false
        case (.window, .newWindow): true
        case (.window, _): false
        case (.tab, .newTab), (.tab, .newWindow): true
        case (.tab(let live), .setOption): live
        }
    }

    /// Parses `--key value` pairs as typed (values as TOML: `15`, `true`, `'x'`; anything
    /// else is text, so `#101010` and `Fira Code` need no quotes), checks each setting is
    /// allowed here and its value is valid. Errors read like `--font-size: expected a number`.
    public static func parse(_ raw: [String: String], for use: Use) -> Result<[String: TOMLValue], ParseError> {
        var errors: [String] = []
        var table: [String: TOMLValue] = [:]
        for key in raw.keys.sorted() {
            guard let setting = ConfigSchema.settings.first(where: { $0.key == key }) else {
                errors.append("--\(key): unknown setting (see `lite help`)")
                continue
            }
            guard allows(setting, use) else {
                errors.append("--\(key): \(whyNot(setting, use))")
                continue
            }
            if key == "env" {
                // --env NAME=value, repeatable: the CLI joins them with NUL (which no
                // environment value can contain).
                var entries: [String: TOMLValue] = [:]
                for item in raw[key]!.split(separator: "\0", omittingEmptySubsequences: true) {
                    guard let eq = item.firstIndex(of: "="), eq != item.startIndex else {
                        errors.append("--env: expected NAME=value, got \"\(item)\""); continue
                    }
                    entries[String(item[..<eq])] = value(fromCommandLine: String(item[item.index(after: eq)...]))
                }
                table[key] = .table(entries)
                continue
            }
            table[key] = value(fromCommandLine: raw[key]!)
        }
        // Validate the values the way the config does, on a throwaway profile.
        var scratch = Config()
        var diagnostics: [Config.Diagnostic] = []
        scratch.apply(table, context: "", isProfile: true, diagnostics: &diagnostics)
        for d in diagnostics {
            // "`font-size`: expected a number" → "--font-size: expected a number"
            var message = d.message
            if message.hasPrefix("`"), let end = message.dropFirst().firstIndex(of: "`") {
                message = "--" + message[message.index(after: message.startIndex)..<end] + message[message.index(after: end)...]
            }
            errors.append(message)
        }
        return errors.isEmpty ? .success(table) : .failure(ParseError(messages: errors))
    }

    public struct ParseError: Error, Sendable, CustomStringConvertible {
        public var messages: [String]
        public var description: String { messages.joined(separator: "\n") }
    }

    private static func whyNot(_ s: ConfigSchema.Setting, _ use: Use) -> String {
        if s.appWide { return "applies to the whole app, so it's only set in the config" }
        if s.key == "profile" { return "use --profile (-p) to choose a profile" }
        switch s.override {
        case .none: return "can't be set on the command line, only in the config"
        case .window: return "sets a new window's size, so it's only for new-window"
        case .tab: return "only applies when a tab opens (use it with new-tab or new-window)"
        }
    }

    /// A command-line value as TOML: a number, boolean or quoted string if it parses as
    /// one, else the text itself.
    public static func value(fromCommandLine raw: String) -> TOMLValue {
        if case .table(let t)? = try? TOMLDecoder().decode(TOMLValue.self, from: "v = \(raw)"), let v = t["v"] {
            switch v {
            case .string, .integer, .float, .boolean: return v
            default: break
            }
        }
        return .string(raw)
    }

    /// `config` with `overrides` on top (they were validated by `parse`).
    public static func applied(_ overrides: [String: TOMLValue], to config: Config) -> Config {
        guard !overrides.isEmpty else { return config }
        var c = config
        var ignored: [Config.Diagnostic] = []
        c.apply(overrides, context: "", isProfile: true, diagnostics: &ignored)
        return c
    }

    /// A value written as TOML, for `get-option` and `lite list`.
    public static func render(_ v: TOMLValue) -> String {
        switch v {
        case .string(let s): s.contains("'") ? "\"\(s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"" : "'\(s)'"
        case .integer(let n): String(n)
        case .float(let d): d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
        case .boolean(let b): String(b)
        case .array(let items): "[" + items.map(render).joined(separator: ", ") + "]"
        case .table(let t): t.isEmpty ? "{}" : "{ " + t.keys.sorted().map { "\($0) = \(render(t[$0]!))" }.joined(separator: ", ") + " }"
        default: "\(v)"
        }
    }
}

extension Config {
    /// The current value of a setting the command line can name (`ConfigOverrides.allKeys`),
    /// written as TOML would; nil when it's unset (its default is used).
    public func settingValue(_ key: String) -> TOMLValue? {
        func hex(_ c: RGB) -> TOMLValue { .string(String(format: "#%02x%02x%02x", c.r, c.g, c.b)) }
        func number(_ d: Double) -> TOMLValue { d == d.rounded() ? .integer(Int64(d)) : .float(d) }
        switch key {
        case "font-family": return fontFamily.map(TOMLValue.string)
        case "font-size": return number(fontSize)
        case "background": return hex(palette.background)
        case "background-opacity": return number(backgroundOpacity)
        case "background-blur": return .boolean(backgroundBlur)
        case "background-blur-radius": return number(backgroundBlurRadius)
        case "background-opacity-cells": return .boolean(backgroundOpacityCells)
        case "foreground": return hex(palette.foreground)
        case "cursor-color": return hex(palette.cursor)
        case "cursor-text": return hex(palette.cursorText)
        case "selection-background": return hex(palette.selectionBackground)
        case "selection-foreground": return palette.selectionForeground.map(hex) ?? .string("")
        case "option-as-meta": return .string(optionAsMeta.rawValue)
        case "clipboard-access": return .string(clipboardAccess.rawValue)
        case "scrollback-limit": return .integer(Int64(scrollbackLimit))
        case "cursor-style":
            let name = switch cursorStyle { case .bar: "bar"; case .underline: "underline"; default: "block" }
            return .string(name)
        case "cursor-blink": return .boolean(cursorBlink)
        case "notifications": return .boolean(notifications)
        case "notify-on-bell": return .boolean(notifyOnBell)
        case "window-padding":
            switch windowPadding {
            case .points(let p)?: return number(p)
            case .em(let e)?: return .string((e == e.rounded() ? String(Int(e)) : String(e)) + "em")
            case nil: return nil
            }
        case "window-width": return windowWidth.map { .integer(Int64($0)) }
        case "window-height": return windowHeight.map { .integer(Int64($0)) }
        case "window-maximize", "window-maximise": return .boolean(windowMaximize)
        case "inherit-working-directory": return .boolean(inheritWorkingDirectory)
        case "command": return command.map { .array($0.map(TOMLValue.string)) }
        case "env":
            guard !env.isEmpty else { return nil }
            return .table(env.mapValues { v in
                switch v { case .set(let s): .string(s); case .unset: .boolean(false) }
            })
        default: return nil
        }
    }
}
