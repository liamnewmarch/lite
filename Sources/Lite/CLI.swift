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
        let opts = Options(rest)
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
            let reply = send(.init(command: command, tab: opts.tab, run: opts.value("--command"),
                                   cwd: opts.value("--cwd").map(absolute), profile: opts.value("--profile")))
            if opts.json { printJSON(reply.tab); return }
            if let id = reply.tab?.id { print(id) }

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
        var json = false

        init(_ args: [String]) {
            var i = 0
            while i < args.count {
                let a = args[i]
                if a == "--json" {
                    json = true
                } else if a == "--" {
                    positional += args[(i + 1)...]
                    break
                } else if ["-t", "--tab", "--command", "--cwd", "--timeout", "--profile"].contains(a) {
                    guard i + 1 < args.count else { CLI.fail("\(a) needs a value") }
                    named[a == "--tab" ? "-t" : a] = args[i + 1]
                    i += 1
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
        FileHandle.standardError.write(Data("lite: \(message)\n".utf8))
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

    static let help = """
    lite — Lite terminal from the command line

    Usage:
      lite                         open Lite
      lite help | --help | -h      this help
      lite --version
      lite --skill                 instructions for AI agents driving Lite
      lite install-skill           add a Claude Code skill (~/.claude/skills/lite) pointing at --skill
      lite config-schema           print the config's JSON Schema (also in Lite.app/Contents/Resources)

    Controlling the running app (needs `control-socket = true` in the config):
      lite list [--json]                           tabs: id, window, size, title
      lite new-window [--profile NAME] [--command CMD] [--cwd DIR]
                                                   open a window; prints the new tab's id
      lite new-tab [-t ID] [--profile NAME] [--command CMD] [--cwd DIR]
                                                   open a tab next to tab ID (default: the focused one)
      lite send-text -t ID TEXT                    type text (no Enter: use send-keys enter)
      lite send-keys -t ID KEY...                  press keys, e.g. enter ctrl+c shift+tab cmd+k up f5
      lite read-screen [-t ID] [--json]            print the visible screen (--json: cursor, modes, title)
      lite wait-for -t ID PATTERN [--timeout MS]   wait until a line matches a regex (default 10000 ms);
                                                   prints it; exits 2 on timeout
      lite screenshot [-t ID] FILE.png             render the tab as the app draws it
      lite close -t ID                             close a tab, without asking

    --command runs through your login shell, so PATH and your profile apply. Keys use the
    same names as `keybind` in the config. Errors go to stderr with exit status 1.
    LITE_CONTROL_SOCKET=PATH uses a different socket (and turns it on in an app started with it).
    """
}
