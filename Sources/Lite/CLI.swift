import AppKit
import TermCore

/// The `lite` command (`make install` links `~/.local/bin/lite` to the app's binary).
///
/// - `lite` with no arguments opens the app (like clicking it in the Dock).
/// - `lite <command>` talks to the running app over the control socket (`Control`).
/// - `lite help`, `--help`, `-h`: usage. `lite --skill`: instructions for agents.
///
/// The binary is the app itself, so this runs before any AppKit setup and exits.
/// It's command mode when invoked as `lite` (lowercase, i.e. through the link) or
/// when the first argument is a command; otherwise the app starts normally
/// (`Lite.app` from the Dock, `make run`, `--snapshot`, `-e`…).
enum CLI {
    static let commands: Set<String> = [
        "help", "--help", "-h", "--version", "version", "--skill", "install-skill", "config-schema",
        "list", "new-tab", "new-window", "send-text", "send-keys", "read-screen", "wait-for", "screenshot", "close",
        "set-option", "get-option",
    ]

    static func runIfRequested() {
        let argv = CommandLine.arguments
        let invokedAsLite = (argv[0] as NSString).lastPathComponent == "lite"
        let args = Array(argv.dropFirst())
        guard let command = args.first else {
            if invokedAsLite { openApp() }
            return
        }
        guard commands.contains(command) else {
            if invokedAsLite { fail("unknown command \"\(command)\" (see `lite help`)") }
            return
        }
        run(command, Array(args.dropFirst()))
        exit(0)
    }

    // MARK: - Commands

    private static func run(_ command: String, _ rest: [String]) {
        // Commands that take settings as `--key value` (`--font-size 15`, `-c` = `--command`).
        let takesSettings = ["new-tab", "new-window", "set-option"].contains(command)
        let opts = Options(rest, settings: takesSettings)
        switch command {
        case "help", "--help", "-h":
            print(help)
        case "--version", "version":
            print("lite \(LiteInfo.version)")
        case "--skill":
            print(Skill.text)
        case "install-skill":
            installSkill()
        case "config-schema":
            do { try FileHandle.standardOutput.write(contentsOf: ConfigSchema.json) } catch {
                fail("couldn't write the schema: \(error.localizedDescription)")
            }

        case "list":
            let reply = send(.init(command: "list"))
            if opts.json { printJSON(reply.tabs ?? []); return }
            for t in reply.tabs ?? [] {
                let flags = [t.focused ? "focused" : nil, t.program.map { "running \($0)" }].compactMap { $0 }
                print("\(t.id)\twindow \(t.window)\t\(t.cols)x\(t.rows)\t\(t.profile ?? "")\t\(t.title)"
                      + (flags.isEmpty ? "" : "\t(\(flags.joined(separator: ", ")))"))
            }

        case "new-tab", "new-window":
            let reply = send(.init(command: command, tab: opts.tab, run: opts.value("--exec"),
                                   cwd: opts.value("--cwd").map(absolute), profile: opts.value("--profile"),
                                   options: opts.settings))
            if opts.json { printJSON(reply.tab); return }
            if let id = reply.tab?.id { print(id) }

        case "set-option":
            guard !opts.settings.isEmpty else { fail("set-option needs settings, e.g. --font-size 18 (see `lite help`)") }
            let reply = send(.init(command: command, tab: opts.requireTab(command), options: opts.settings))
            if opts.json { printJSON(reply.tab) }

        case "get-option":
            let reply = send(.init(command: command, tab: opts.tab, keys: opts.positional))
            let options = reply.options ?? []
            if opts.json { printJSON(options); return }
            let width = options.map(\.key.count).max() ?? 0
            for o in options {
                let line = "\(o.key.padding(toLength: width, withPad: " ", startingAt: 0)) = \(o.value ?? "(unset)")"
                print(o.source == "command line" ? line + "   # command line" : line)
            }

        case "send-text":
            let text = opts.positional.joined(separator: " ")
            guard !text.isEmpty else { fail("send-text needs the text to type") }
            _ = send(.init(command: command, tab: opts.requireTab(command), text: text))

        case "send-keys":
            guard !opts.positional.isEmpty else { fail("send-keys needs one or more keys, e.g. ctrl+c enter") }
            _ = send(.init(command: command, tab: opts.requireTab(command), keys: opts.positional))

        case "read-screen":
            let reply = send(.init(command: command, tab: opts.tab))
            guard let screen = reply.screen else { fail("no screen") }
            if opts.json { printJSON(screen); return }
            var lines = screen.lines
            while lines.last?.isEmpty == true { lines.removeLast() }
            print(lines.joined(separator: "\n"))

        case "wait-for":
            guard let pattern = opts.positional.first else { fail("wait-for needs a pattern (a regular expression)") }
            let regex: NSRegularExpression
            do { regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) } catch {
                fail("invalid pattern: \(error.localizedDescription)")
            }
            let tab = opts.requireTab(command)
            let timeout = Double(opts.value("--timeout") ?? "10000").map { $0 / 1000 } ?? 10
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                let text = (send(.init(command: "read-screen", tab: tab)).screen?.lines ?? []).joined(separator: "\n")
                if let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let r = Range(m.range, in: text) {
                    let line = text[text.lineRange(for: r)].trimmingCharacters(in: .newlines)
                    print(line)
                    return
                }
                if Date() > deadline {
                    FileHandle.standardError.write(Data("lite: timed out waiting for /\(pattern)/\n".utf8))
                    exit(2)
                }
                Thread.sleep(forTimeInterval: 0.1)
            }

        case "screenshot":
            guard let path = opts.positional.first else { fail("screenshot needs a file name, e.g. out.png") }
            _ = send(.init(command: command, tab: opts.tab, path: absolute(path)))

        case "close":
            _ = send(.init(command: command, tab: opts.requireTab(command)))

        default:
            fail("unknown command \"\(command)\"")
        }
    }

    // MARK: - Helpers

    private struct Options {
        var positional: [String] = []
        var named: [String: String] = [:]
        /// Settings as typed (`--font-size 15` → "font-size": "15"), for commands that take them.
        var settings: [String: String] = [:]
        var json = false

        /// Lite's own flags; with `settings`, any other `--key value` / `--key=value` is a setting.
        private static let flags: [String: String] = [
            "-t": "-t", "--tab": "-t", "-p": "--profile", "--profile": "--profile",
            "-e": "--exec", "--exec": "--exec", "--cwd": "--cwd", "--timeout": "--timeout",
        ]

        init(_ args: [String], settings takesSettings: Bool = false) {
            var i = 0
            func next(_ a: String) -> String {
                guard i + 1 < args.count else { CLI.fail("\(a) needs a value") }
                i += 1
                return args[i]
            }
            while i < args.count {
                let a = args[i]
                if a == "--json" {
                    json = true
                } else if a == "--" {
                    positional += args[(i + 1)...]
                    break
                } else if let name = Self.flags[a] {
                    named[name] = next(a)
                } else if takesSettings, a == "-c" {
                    settings["command"] = next(a)
                } else if takesSettings, a.hasPrefix("--"), a.count > 2 {
                    let body = a.dropFirst(2)
                    let key: String, value: String
                    if let eq = body.firstIndex(of: "=") {
                        (key, value) = (String(body[..<eq]), String(body[body.index(after: eq)...]))
                    } else {
                        (key, value) = (String(body), next(a))
                    }
                    // --env NAME=value is repeatable: joined with NUL, split by ConfigOverrides.
                    if key == "env", let earlier = settings[key] { settings[key] = earlier + "\0" + value }
                    else { settings[key] = value }
                } else {
                    positional.append(a)
                }
                i += 1
            }
        }

        func value(_ name: String) -> String? { named[name] }

        var tab: Int? {
            guard let v = named["-t"] else { return nil }
            guard let n = Int(v) else { CLI.fail("-t needs a tab id (see `lite list`)") }
            return n
        }

        /// Commands that type or close never guess the tab: the focused one may be the user's.
        func requireTab(_ command: String) -> Int {
            guard let t = tab else { CLI.fail("\(command) needs -t ID (see `lite list`)") }
            return t
        }
    }

    private static func send(_ request: Control.Request) -> Control.Response {
        let reply: Control.Response
        do {
            reply = try Control.send(request)
        } catch {
            if case Control.SocketError.system(_, let code) = error, code == ENOENT || code == ECONNREFUSED {
                fail("Lite isn't running, or its control socket is off.\nTurn it on with `control-socket = true` in \(Config.fileURL.path).")
            }
            fail("\(error)")
        }
        if !reply.ok { fail(reply.error ?? "failed") }
        return reply
    }

    private static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(value) { print(String(decoding: data, as: UTF8.self)) }
    }

    /// Paths are resolved here: the app's working directory isn't the shell's.
    private static func absolute(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
    }

    static func fail(_ message: String) -> Never {
        // One "lite:" per line, so each of several problems reads on its own.
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false).map { "lite: \($0)\n" }
        FileHandle.standardError.write(Data(lines.joined().utf8))
        exit(1)
    }

    /// `lite` alone: open the app this binary belongs to (resolving the link).
    private static func openApp() {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app" else { fail("can't find Lite.app from \(exe.path)") }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [app.path]
        do { try open.run(); open.waitUntilExit() } catch { fail("couldn't open \(app.path): \(error)") }
        exit(open.terminationStatus)
    }

    /// Writes a small Claude Code skill that points at `lite --skill`.
    private static func installSkill() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills/lite")
        let file = dir.appendingPathComponent("SKILL.md")
        let marker = "<!-- written by `lite install-skill` -->"
        if let existing = try? String(contentsOf: file, encoding: .utf8), !existing.contains(marker) {
            fail("\(file.path) exists and wasn't written by lite; not replacing it")
        }
        let body = """
        ---
        name: lite
        description: Drive the Lite terminal app with the `lite` command: open tabs and windows, type into them, read the screen, wait for output, take screenshots. Use to test Lite's interactive behaviour or to run programs in Lite.
        ---
        \(marker)

        Run `lite --skill` and follow what it prints. It describes the `lite` you have installed.

        """
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try body.write(to: file, atomically: true, encoding: .utf8)
            print("Wrote \(file.path)")
        } catch {
            fail("couldn't write \(file.path): \(error)")
        }
    }

    static var help: String {
        let tab = ConfigOverrides.keys(for: .newTab)
        let window = ConfigOverrides.keys(for: .newWindow).filter { !tab.contains($0) && $0 != "window-maximise" }
        let live = ConfigOverrides.keys(for: .setOption)
        func wrap(_ keys: [String]) -> String {
            var lines: [String] = [], line = "   "
            for k in keys.map({ "--\($0)" }) {
                if line.count + k.count + 1 > 92 { lines.append(line); line = "   " }
                line += " " + k
            }
            return (lines + [line]).joined(separator: "\n")
        }
        return """
        lite — Lite terminal from the command line

        Usage:
          lite                         open Lite
          lite help | --help | -h      this help
          lite --version
          lite --skill                 instructions for AI agents driving Lite
          lite install-skill           add a Claude Code skill (~/.claude/skills/lite) pointing at --skill
          lite config-schema           print the config's JSON Schema (also in Lite.app/Contents/Resources)

        Controlling the running app (needs `control-socket = true` in the config):
          lite list [--json]                           tabs: id, window, size, profile, title
          lite new-window [OPTIONS] [SETTINGS]         open a window; prints the new tab's id
          lite new-tab [-t ID] [OPTIONS] [SETTINGS]    open a tab next to tab ID (default: the focused one)
          lite set-option -t ID SETTINGS               change settings of an open tab, now
          lite get-option [-t ID] [SETTING...] [--json]
                                                       show a tab's settings (all, or the ones named)
          lite send-text -t ID TEXT                    type text (no Enter: use send-keys enter)
          lite send-keys -t ID KEY...                  press keys, e.g. enter ctrl+c shift+tab cmd+k up f5
          lite read-screen [-t ID] [--json]            print the visible screen (--json: cursor, modes, title)
          lite wait-for -t ID PATTERN [--timeout MS]   wait until a line matches a regex (default 10000 ms);
                                                       prints it; exits 2 on timeout
          lite screenshot [-t ID] FILE.png             render the tab as the app draws it
          lite close -t ID                             close a tab, without asking

        OPTIONS for new-window and new-tab:
          -p, --profile NAME     use this profile (error if there's none by that name)
          -e, --exec CMD         run CMD through your login shell (so PATH and your profile apply);
                                 the tab closes when it exits
          --cwd DIR              start in DIR

        SETTINGS are config settings as --name value (or --name=value), on top of the profile and
        kept by the tab when the config reloads. Values are read as TOML (15, true, 'text'); anything
        else is text, so --background '#101010' and --font-family 'Fira Code' just work.
          new-tab, new-window:
        \(wrap(tab))
          new-window only:
        \(wrap(window))
          set-option (an open tab can change these):
        \(wrap(live))
          -c is short for --command: a program to run instead of your shell, as a full path then
          arguments, run directly (unlike --exec).
          --env NAME=value sets an environment variable (repeat it for more; NAME=false removes one),
          on top of the profile's [env]; ~ and $NAME expand.

        Keys use the same names as [keybind] in the config. Errors go to stderr with exit status 1.
        LITE_CONTROL_SOCKET=PATH uses a different socket (and turns it on in an app started with it).
        """
    }
}
