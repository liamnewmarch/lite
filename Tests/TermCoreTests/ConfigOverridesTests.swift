import Testing
import TOML
@testable import TermCore

@Suite struct ConfigOverridesTests {
    @Test func valuesAreReadAsTOMLElseText() {
        #expect(ConfigOverrides.value(fromCommandLine: "15") == .integer(15))
        #expect(ConfigOverrides.value(fromCommandLine: "1.5") == .float(1.5))
        #expect(ConfigOverrides.value(fromCommandLine: "true") == .boolean(true))
        #expect(ConfigOverrides.value(fromCommandLine: "'x y'") == .string("x y"))
        #expect(ConfigOverrides.value(fromCommandLine: "#101010") == .string("#101010"))
        #expect(ConfigOverrides.value(fromCommandLine: "Fira Code") == .string("Fira Code"))
        #expect(ConfigOverrides.value(fromCommandLine: "1em") == .string("1em"))
        #expect(ConfigOverrides.value(fromCommandLine: "{ 1 = 2 }") == .string("{ 1 = 2 }")) // tables aren't values here
    }

    @Test func commandLineBeatsProfileBeatsDefault() throws {
        let (file, d) = ConfigFile.parse("""
        font-size = 14
        background = '#000000'
        cursor-blink = true
        [[profiles]]
        profile = 'Work'
        font-size = 16
        background = '#0b1020'
        """)
        #expect(d.isEmpty)
        let overrides = try ConfigOverrides.parse(["font-size": "20"], for: .newTab).get()
        let work = ConfigOverrides.applied(overrides, to: file.profile(named: "Work"))
        #expect(work.fontSize == 20)                                 // command line
        #expect(work.palette.background == RGB(hex: 0x0B1020))       // profile
        #expect(work.cursorBlink)                                    // default profile
        #expect(work.scrollbackLimit == Config().scrollbackLimit)    // built-in default
    }

    @Test func whichSettingsEachCommandTakes() {
        func errors(_ raw: [String: String], _ use: ConfigOverrides.Use) -> [String] {
            if case .failure(let e) = ConfigOverrides.parse(raw, for: use) { return e.messages }
            return []
        }
        #expect(errors(["font-size": "15", "background": "#101010", "command": "/bin/sh -l"], .newTab).isEmpty)
        #expect(errors(["window-width": "100", "window-maximize": "true"], .newWindow).isEmpty)
        #expect(errors(["window-width": "100"], .newTab) == ["--window-width: sets a new window's size, so it's only for new-window"])
        #expect(errors(["command": "/bin/sh"], .setOption) == ["--command: only applies when a tab opens (use it with new-tab or new-window)"])
        #expect(errors(["control-socket": "true"], .newWindow) == ["--control-socket: applies to the whole app, so it's only set in the config"])
        #expect(errors(["profile": "Work"], .newTab) == ["--profile: use --profile (-p) to choose a profile"])
        #expect(errors(["palette": "{ 1 = '#ff0000' }"], .newTab) == ["--palette: can't be set on the command line, only in the config"])
        #expect(errors(["font-szie": "15"], .newTab) == ["--font-szie: unknown setting (see `lite help`)"])
        #expect(errors(["font-size": "big", "cursor-style": "beam"], .newTab) == [
            "--cursor-style: expected 'block', 'bar' or 'underline'",
            "--font-size: expected a number",
        ])
    }

    @Test func settingValuesReadBack() {
        var c = Config()
        c.fontSize = 14.5
        c.windowPadding = .em(1)
        #expect(c.settingValue("font-size") == .float(14.5))
        #expect(c.settingValue("window-padding") == .string("1em"))
        #expect(c.settingValue("background") == .string("#000000"))
        #expect(c.settingValue("font-family") == nil)
        c.backgroundOpacity = 0.85
        #expect(c.settingValue("background-opacity") == .float(0.85))
        #expect(c.settingValue("background-blur") == .boolean(true))
        #expect(c.settingValue("background-blur-radius") == .integer(20))
        #expect(c.settingValue("background-opacity-cells") == .boolean(true))
        #expect(ConfigOverrides.render(.string("#101010")) == "'#101010'")
        #expect(ConfigOverrides.render(.float(18)) == "18")
        #expect(ConfigOverrides.render(.array([.string("/bin/sh"), .string("-l")])) == "['/bin/sh', '-l']")
        // Every key the command line can name reads back without a crash.
        for key in ConfigOverrides.allKeys { _ = c.settingValue(key) }
    }
}
