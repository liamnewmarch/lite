import Foundation
import TOML
import Testing
@testable import TermCore

@Suite struct EnvConfigTests {
    @Test func entries() {
        let (file, d) = ConfigFile.parse("""
        [env]
        EDITOR = 'hx'
        PORT = 3000
        RATIO = 1.5
        NODE_ENV = false
        """)
        #expect(d.isEmpty)
        #expect(file.defaultProfile.env == ["EDITOR": .set("hx"), "PORT": .set("3000"), "RATIO": .set("1.5"),
                                            "NODE_ENV": .unset])
    }

    @Test func problems() {
        let (file, d) = ConfigFile.parse("""
        [env]
        1X = 'a'
        'A-B' = 'b'
        YES = true
        LIST = ['x']
        NUL = "a\\u0000b"
        OK = 'fine'
        """)
        let m = d.map(\.message)
        #expect(m.contains { $0.contains("\"1X\" isn't a valid variable name") })
        #expect(m.contains { $0.contains("\"A-B\" isn't a valid variable name") })
        #expect(m.contains { $0.contains("\"YES\": expected text, or false to remove it") })
        #expect(m.contains { $0.contains("\"LIST\": expected text") })
        #expect(m.contains { $0.contains("\"NUL\": can't contain a NUL character") })
        #expect(file.defaultProfile.env == ["OK": .set("fine")])
        #expect(ConfigFile.parse("env = 'x'").1.map(\.message).contains { $0.contains("expected a table") })
    }

    @Test func profilesMergeEntryByEntry() {
        let (file, d) = ConfigFile.parse("""
        [env]
        A = 'default'
        B = 'kept'
        C = 'removed in Work'

        [[profiles]]
        profile = 'Work'
        env = { A = 'work', C = false, D = 'new' }
        """)
        #expect(d.isEmpty)
        #expect(file.profile(named: "Work").env == ["A": .set("work"), "B": .set("kept"), "C": .unset, "D": .set("new")])
        #expect(file.defaultProfile.env["A"] == .set("default"))
    }
}

@Suite struct EnvApplyTests {
    private let base = ["HOME": "/Users/me", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "OLD": "x"]
    private func expand(_ s: String) -> String { ShellCommand.expand(s, from: base, home: "/Users/me") }

    @Test func expansion() {
        #expect(expand("~/bin:$PATH") == "/Users/me/bin:/usr/bin:/bin")
        #expect(expand("a:~/x:~") == "a:/Users/me/x:/Users/me")
        #expect(expand("~") == "/Users/me")
        #expect(expand("x~y ~user a~/b") == "x~y ~user a~/b") // only at the start or after ':'
        #expect(expand("${HOME}/y") == "/Users/me/y")
        #expect(expand("$HOME_DIR") == "")                  // the whole name, unknown → empty
        #expect(expand("${HOME}_DIR") == "/Users/me_DIR")
        #expect(expand("cost $$5") == "cost $5")
        #expect(expand("$1 and $ and end$") == "$1 and $ and end$")
        #expect(expand("${unclosed") == "${unclosed")
        #expect(expand("${1X}") == "${1X}")
    }

    @Test func applying() {
        let env = ShellCommand.applying(["PATH": .set("~/bin:$PATH"), "TERM": .set("xterm-kitty"), "OLD": .unset,
                                         "NEW": .set("$PATH"), "SELF": .set("$NEW")],
                                        to: base, home: "/Users/me")
        #expect(env["PATH"] == "/Users/me/bin:/usr/bin:/bin")
        #expect(env["TERM"] == "xterm-kitty")  // an entry can override Lite's own
        #expect(env["OLD"] == nil)
        #expect(env["NEW"] == "/usr/bin:/bin") // the base PATH, not the entry
        #expect(env["SELF"] == "")             // entries don't see each other
    }

    @Test func reachesTheChild() async throws {
        let c = Capture()
        let env = ShellCommand.applying(["LITE_TEST_VAR": .set("from-env ~/x")],
                                        to: ShellCommand.terminalEnvironment(base: [:]), home: "/h")
        _ = try PTYProcess(
            command: ShellCommand(path: "/bin/sh", arguments: ["/bin/sh", "-c", "echo \"[$LITE_TEST_VAR]\""],
                                  environment: env, workingDirectory: "/tmp"),
            size: .init(cols: 80, rows: 24),
            onData: { bytes in c.output.withLock { $0.append(contentsOf: bytes) } },
            onExit: { code in c.exitCode.withLock { $0 = code } })
        #expect(await c.wait { c.text.contains("[from-env ~/x]") }) // ~ only expands at the start
    }
}

@Suite struct EnvOverrideTests {
    @Test func commandLine() throws {
        let table = try ConfigOverrides.parse(["env": "A=1\0B=false\0C=x=y\0D="], for: .newTab).get()
        guard case .table(let t)? = table["env"] else { Issue.record("no env table"); return }
        #expect(t["A"] == .integer(1) && t["B"] == .boolean(false) && t["C"] == .string("x=y") && t["D"] == .string(""))
        let applied = ConfigOverrides.applied(table, to: Config())
        #expect(applied.env == ["A": .set("1"), "B": .unset, "C": .set("x=y"), "D": .set("")])
    }

    @Test func commandLineErrors() {
        guard case .failure(let e) = ConfigOverrides.parse(["env": "NOEQUALS\0=x\01X=y"], for: .newTab) else {
            Issue.record("expected errors"); return
        }
        #expect(e.messages.contains("--env: expected NAME=value, got \"NOEQUALS\""))
        #expect(e.messages.contains("--env: expected NAME=value, got \"=x\""))
        #expect(e.messages.contains { $0.contains("\"1X\" isn't a valid variable name") })
        guard case .failure(let s) = ConfigOverrides.parse(["env": "A=1"], for: .setOption) else {
            Issue.record("set-option should refuse env"); return
        }
        #expect(s.messages.contains { $0.contains("only applies when a tab opens") })
    }

    @Test func layeredOverTheProfile() throws {
        var profile = Config()
        profile.env = ["A": .set("profile"), "B": .set("kept")]
        let o = try ConfigOverrides.parse(["env": "A=cli"], for: .newTab).get()
        #expect(ConfigOverrides.applied(o, to: profile).env == ["A": .set("cli"), "B": .set("kept")])
    }

    @Test func rendered() {
        var c = Config()
        #expect(c.settingValue("env") == nil)
        c.env = ["B": .unset, "A": .set("it's")]
        #expect(c.settingValue("env").map(ConfigOverrides.render) == "{ A = \"it's\", B = false }")
    }
}
