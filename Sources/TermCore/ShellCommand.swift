import Foundation

/// What to run on a new PTY, plus the environment it runs with.
public struct ShellCommand: Sendable {
    public var path: String
    /// Full argv including argv[0].
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: String?

    public init(path: String, arguments: [String], environment: [String: String], workingDirectory: String?) {
        self.path = path
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }

    /// The user's login shell, the way Terminal.app-style emulators launch it.
    ///
    /// - The shell comes from the passwd database, not `$SHELL`: apps launched from
    ///   Finder/Dock get a minimal launchd environment where `$SHELL` may be stale or missing.
    /// - argv[0] is `-zsh` (leading dash): the traditional login-shell signal, so it
    ///   reads `/etc/zprofile` (which runs `path_helper` to build a proper `$PATH`).
    ///
    /// - `directory`: where to start (e.g. the current tab's directory); defaults to home.
    /// - `command`: run this via the login shell's `-l -c` instead of an interactive shell
    ///   (`Lite -e "…"`, the settings editor), with the user's profile loaded.
    public static func loginShell(base: [String: String] = ProcessInfo.processInfo.environment,
                                  directory: String? = nil, command: String? = nil) -> ShellCommand {
        let user = UserInfo.current()
        let shell = user.shell
        let name = (shell as NSString).lastPathComponent
        let cwd = existingDirectory(directory)
        return ShellCommand(
            path: shell,
            // With -c the shell is non-interactive, and bash then reads its profile only
            // with an explicit -l (the leading dash isn't enough), so pass both.
            arguments: ["-\(name)"] + (command.map { ["-l", "-c", $0] } ?? []),
            environment: terminalEnvironment(base: base, user: user),
            workingDirectory: cwd ?? user.home
        )
    }

    /// A specific program (`command` in the config): argv[0] is the path, run directly.
    public static func program(_ argv: [String], base: [String: String] = ProcessInfo.processInfo.environment,
                               directory: String? = nil) -> ShellCommand {
        let user = UserInfo.current()
        return ShellCommand(
            path: argv[0],
            arguments: argv,
            environment: terminalEnvironment(base: base, user: user),
            workingDirectory: existingDirectory(directory) ?? user.home
        )
    }

    private static func existingDirectory(_ path: String?) -> String? {
        var isDir: ObjCBool = false
        return path.flatMap { FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue ? $0 : nil }
    }

    /// `env` (the config's `[env]`) on top of `environment`: `.unset` removes a variable;
    /// values expand `~` (at the start, or after `:` as in PATH lists) to `home`, and `$NAME`
    /// / `${NAME}` from `environment` as it was *before* these entries (TOML tables have no
    /// order, so entries don't see each other; `PATH = '~/bin:$PATH'` extends the real PATH).
    /// Unknown names expand to nothing, like a shell; `$$` is a `$`, and a `$` not followed by
    /// a name stays as it is.
    public static func applying(_ env: [String: Config.EnvValue], to environment: [String: String],
                                home: String) -> [String: String] {
        var out = environment
        for (name, value) in env {
            switch value {
            case .unset: out[name] = nil
            case .set(let raw): out[name] = expand(raw, from: environment, home: home)
            }
        }
        return out
    }

    static func expand(_ s: String, from env: [String: String], home: String) -> String {
        let c = Array(s)
        var out = ""
        var i = 0
        func isNameStart(_ ch: Character) -> Bool { ch == "_" || (ch.isASCII && ch.isLetter) }
        func isName(_ ch: Character) -> Bool { isNameStart(ch) || (ch.isASCII && ch.isNumber) }
        while i < c.count {
            let ch = c[i]
            // ~ at the start of a value or of a :-separated element, alone or before / or :.
            if ch == "~", i == 0 || c[i - 1] == ":", i + 1 == c.count || c[i + 1] == "/" || c[i + 1] == ":" {
                out += home; i += 1; continue
            }
            guard ch == "$", i + 1 < c.count else { out.append(ch); i += 1; continue }
            let next = c[i + 1]
            if next == "$" { out.append("$"); i += 2; continue }
            if next == "{", let close = c[(i + 2)...].firstIndex(of: "}"), close > i + 2,
               isNameStart(c[i + 2]), c[(i + 2)..<close].allSatisfy(isName) {
                out += env[String(c[(i + 2)..<close])] ?? ""
                i = close + 1; continue
            }
            if isNameStart(next) {
                var j = i + 1
                while j < c.count && isName(c[j]) { j += 1 }
                out += env[String(c[(i + 1)..<j])] ?? ""
                i = j; continue
            }
            out.append(ch); i += 1 // a lone $
        }
        return out
    }

    /// Environment for a child of the terminal: the inherited environment with
    /// terminal-identity variables replaced.
    public static func terminalEnvironment(base: [String: String], user: UserInfo = .current()) -> [String: String] {
        var env = base
        // Variables describing *another* terminal (e.g. when launched via `make run`
        // from Ghostty/iTerm) would mislead programs about capabilities.
        for key in env.keys where key.hasPrefix("ITERM_") || key.hasPrefix("GHOSTTY_")
            || key.hasPrefix("KITTY_") || key.hasPrefix("WEZTERM_") || key.hasPrefix("VTE_") {
            env[key] = nil
        }
        for key in ["TERM_SESSION_ID", "TERMINFO", "LINES", "COLUMNS", "LC_TERMINAL", "LC_TERMINAL_VERSION"] {
            env[key] = nil
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Lite"
        env["TERM_PROGRAM_VERSION"] = LiteInfo.version
        env["SHELL"] = user.shell
        env["HOME"] = env["HOME"] ?? user.home
        env["USER"] = env["USER"] ?? user.name
        env["LOGNAME"] = env["LOGNAME"] ?? user.name
        // Finder-launched apps often have no locale set; without one, many programs
        // fall back to ASCII and mangle UTF-8.
        if env["LANG"] == nil && env["LC_ALL"] == nil && env["LC_CTYPE"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        return env
    }
}

public enum LiteInfo {
    /// Calendar versioning (year.month.day of the release, `-N` for another release that day;
    /// see `AppVersion`). Keep in step with Info.plist (a test checks).
    public static let version = "2026.12.17"
    public static let homepage = "https://github.com/liamnewmarch/lite"
}

public struct UserInfo: Sendable {
    public var name: String
    public var home: String
    public var shell: String

    public static func current() -> UserInfo {
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        let rc = getpwuid_r(getuid(), &pwd, &buffer, buffer.count, &result)
        guard rc == 0, result != nil else {
            return UserInfo(name: NSUserName(), home: NSHomeDirectory(), shell: "/bin/zsh")
        }
        let shell = pwd.pw_shell.map { String(cString: $0) } ?? ""
        return UserInfo(
            name: pwd.pw_name.map { String(cString: $0) } ?? NSUserName(),
            home: pwd.pw_dir.map { String(cString: $0) } ?? NSHomeDirectory(),
            shell: shell.isEmpty || !FileManager.default.isExecutableFile(atPath: shell) ? "/bin/zsh" : shell
        )
    }
}
