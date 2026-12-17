import Foundation
import Testing
@testable import TermCore

/// The default profile and the problems found.
private func parse(_ toml: String) -> (Config, [Config.Diagnostic]) {
    let (file, d) = ConfigFile.parse(toml)
    return (file.defaultProfile, d)
}

/// The problems' messages, for checking which settings were reported.
private func messages(_ d: [Config.Diagnostic]) -> [String] { d.map(\.message) }

@Suite struct ConfigTests {
    @Test func emptyIsDefaults() {
        let (c, d) = parse("")
        #expect(c == Config())
        #expect(d.isEmpty)
    }

    @Test func templateParsesToDefaults() {
        let (file, d) = ConfigFile.parse(Config.template())
        #expect(d.isEmpty)
        #expect(file == ConfigFile())
    }

    @Test func parsesValues() {
        let (c, d) = parse("""
        # comment
        font-family = 'JetBrains Mono'
        font-size = 14.5
        background = '#101010'
        foreground = 'c0c0c0'
        palette = { 1 = '#ff0000', 15 = '#ffffff' }
        option-as-meta = 'left'
        scrollback-limit = 5000
        cursor-style = 'bar'
        cursor-blink = true
        quit-after-last-window-closed = true
        """)
        #expect(d.isEmpty)
        #expect(c.fontFamily == "JetBrains Mono")
        #expect(c.fontSize == 14.5)
        #expect(c.palette.background == RGB(hex: 0x101010))
        #expect(c.palette.foreground == RGB(hex: 0xC0C0C0))
        #expect(c.palette.indexed[1] == RGB(hex: 0xFF0000))
        #expect(c.palette.indexed[15] == RGB(hex: 0xFFFFFF))
        #expect(c.palette.indexed[2] == Palette.default.indexed[2]) // only the given ones change
        #expect(c.palette.indexed[196] == RGB(255, 0, 0)) // cube untouched
        #expect(c.optionAsMeta == .left)
        #expect(c.scrollbackLimit == 5000)
        #expect(c.cursorStyle == .bar && c.cursorBlink)
        #expect(c.quitAfterLastWindowClosed)
    }

    @Test func clipboardAccess() {
        #expect(Config().clipboardAccess == .write)
        for (text, value) in [("write", ClipboardAccess.write), ("read-write", .readWrite), ("none", .none)] {
            let (c, d) = parse("clipboard-access = '\(text)'")
            #expect(d.isEmpty)
            #expect(c.clipboardAccess == value)
        }
        let (c, d) = parse("clipboard-access = 'paste'")
        #expect(c.clipboardAccess == .write)
        #expect(messages(d).contains { $0.contains("clipboard-access") })
    }

    @Test func backgroundOpacityAndBlur() {
        #expect(Config().backgroundOpacity == 1)
        #expect(Config().backgroundBlur)
        #expect(Config().backgroundBlurRadius == 20)
        #expect(Config().backgroundOpacityCells)
        var (c, d) = parse("background-opacity = 0.8\nbackground-blur = false\nbackground-blur-radius = 30\nbackground-opacity-cells = false")
        #expect(d.isEmpty)
        #expect(c.backgroundOpacity == 0.8)
        #expect(!c.backgroundBlur)
        #expect(c.backgroundBlurRadius == 30)
        #expect(!c.backgroundOpacityCells)
        (c, d) = parse("background-opacity = 1.5\nbackground-blur-radius = 0")
        #expect(c.backgroundOpacity == 1)
        #expect(c.backgroundBlurRadius == 20)
        #expect(messages(d) == ["`background-blur-radius`: expected a number from 1 to 64",
                                "`background-opacity`: expected a number from 0 to 1"])
        (c, d) = parse("background-opacity = '50%'\nbackground-blur = 20")
        #expect(messages(d) == ["`background-blur`: expected true or false",
                                "`background-opacity`: expected a number"])
    }

    @Test func toml11MultiLineInlineTables() {
        let (c, d) = parse("""
        palette = {
          1 = '#ff0000',   # red
          2 = '#00ff00',
        }
        """)
        #expect(d.isEmpty)
        #expect(c.palette.indexed[1] == RGB(hex: 0xFF0000) && c.palette.indexed[2] == RGB(hex: 0x00FF00))
    }

    @Test func syntaxErrorsHaveLineAndColumnAndRejectTheFile() {
        let (c, d) = parse("font-size = 14\nbackground = \n")
        #expect(c == Config())
        #expect(d.count == 1)
        #expect(d.first?.line == 2)
        #expect(d.first?.message.hasPrefix("column ") == true)
    }

    @Test func badSettingsAreSkippedAndNamed() {
        let (c, d) = parse("""
        font-size = 'huge'
        background = '#12345'
        colour = 'red'
        palette = { 16 = '#000000' }
        font-family = 'Menlo'
        """)
        #expect(messages(d) == [
            "`background`: expected a colour like '#rrggbb'",
            "`colour`: unknown setting",
            "`font-size`: expected a number",
            "`palette`: \"16\" isn't a colour number from 0 to 15",
        ])
        #expect(c.fontFamily == "Menlo")
        #expect(c.palette.background == Palette.default.background)
    }

    @Test func windowPadding() {
        #expect(Config().windowPaddingPoints == nil)
        #expect(parse("window-padding = 12").0.windowPaddingPoints == 12)
        // em follows font-size, whichever order the keys come in.
        let (c, d) = parse("window-padding = '1.5em'\nfont-size = 14")
        #expect(d.isEmpty)
        #expect(c.windowPadding == .em(1.5) && c.windowPaddingPoints == 21)
        let (_, bad) = parse("window-padding = 'wide'")
        #expect(bad.count == 1)
        #expect(parse("window-padding = -1").1.count == 1)
        #expect(parse("window-padding = '20em'").1.count == 1)
    }

    @Test func command() {
        #expect(Config().command == nil)
        let (c, d) = parse(#"command = '/bin/sh -c "echo hi there" x\ y'"#)
        #expect(d.isEmpty)
        #expect(c.command == ["/bin/sh", "-c", "echo hi there", "x y"])
        #expect(parse("command = ['/bin/sh', '-l']").0.command == ["/bin/sh", "-l"])
        #expect(parse("command = 'fish'").1.count == 1)
        #expect(parse("command = '/nonexistent/shell'").1.count == 1)
        #expect(parse("command = \"/bin/sh 'oops\"").1.count == 1)
        #expect(parse("command = [1, 2]").1.count == 1)
    }

    @Test func splitCommand() {
        #expect(Config.splitCommand("  a  b\tc ") == ["a", "b", "c"])
        #expect(Config.splitCommand(#"a "" 'b c' "d\"e" f\ g"#) == ["a", "", "b c", #"d"e"#, "f g"])
        #expect(Config.splitCommand("'unterminated") == nil)
    }

    @Test func windowSize() {
        let (c, d) = parse("window-width = 100\nwindow-height = 30\nwindow-maximise = true")
        #expect(d.isEmpty)
        #expect(c.windowWidth == 100 && c.windowHeight == 30 && c.windowMaximize)
        #expect(Config().windowWidth == nil && !Config().windowMaximize)
        let (_, bad) = parse("window-width = 5\nwindow-height = 'tall'\nwindow-maximize = 'maybe'")
        #expect(bad.count == 3)
    }

    @Test func keyBindingsTable() {
        let (c, d) = parse("""
        [keybind]
        'cmd+k' = 'key:ctrl+k'
        "cmd+=" = 'text:\\e[A'
        'nope' = 'key:ctrl+l'
        """)
        #expect(messages(d) == [#"`keybind`: "nope": unrecognised shortcut "nope""#])
        #expect(c.keyBindings.count == 2)
        #expect(c.keyBindings.contains { $0.trigger == KeyChord("cmd+=") && $0.action == .text("\u{1B}[A") })
    }

    @Test func xdgConfigHome() {
        #expect(Config.directory(environment: ["XDG_CONFIG_HOME": "/tmp/x"]).path == "/tmp/x/lite")
        #expect(Config.directory(environment: [:]).path.hasSuffix("/.config/lite"))
        #expect(Config.fileURL.lastPathComponent == "config.toml")
    }
}

@Suite struct ProfileTests {
    private let toml = """
    profile = 'Personal'
    font-size = 13
    background = '#000000'
    palette = { 1 = '#ff0000', 2 = '#00ff00' }

    [keybind]
    'cmd+k' = 'key:ctrl+k'

    [[profiles]]
    profile = 'Work'
    background = '#0b1020'
    palette = { 2 = '#0000ff' }
    keybind = { 'cmd+k' = 'text:clear\\r', 'cmd+j' = 'key:ctrl+j' }

    [[profiles]]
    profile = 'Server'
    font-size = 15
    """

    @Test func profilesStartFromTheDefaultAndOverride() {
        let (file, d) = ConfigFile.parse(toml)
        #expect(d.isEmpty)
        #expect(file.defaultProfile.profileName == "Personal")
        #expect(file.profiles.map(\.profileName) == ["Work", "Server"])

        let work = file.profile(named: "Work")
        #expect(work.fontSize == 13) // inherited
        #expect(work.palette.background == RGB(hex: 0x0B1020))
        #expect(work.palette.indexed[1] == RGB(hex: 0xFF0000)) // palette merges entry by entry
        #expect(work.palette.indexed[2] == RGB(hex: 0x0000FF))

        // keybind merges too: Work's cmd+k comes later, so it wins; cmd+j is added.
        let k = KeyChord("cmd+k")!
        #expect(work.keyBindings.last { $0.trigger == k }?.action == .text("clear\r"))
        #expect(work.keyBindings.contains { $0.trigger == KeyChord("cmd+j") })
        #expect(file.defaultProfile.keyBindings.last { $0.trigger == k }?.action == .keys(KeyChord("ctrl+k")!))

        #expect(file.profile(named: "Server").fontSize == 15)
        #expect(file.profile(named: "Server").palette.background == RGB(hex: 0x000000))
        #expect(file.profile(named: "Gone") == file.defaultProfile)
        #expect(file.profile(named: nil) == file.defaultProfile)
    }

    @Test func profileProblems() {
        let (file, d) = ConfigFile.parse("""
        control-socket = true

        [[profiles]]
        font-size = 20

        [[profiles]]
        profile = 'Default'

        [[profiles]]
        profile = 'Work'
        control-socket = false
        font-size = 'big'
        """)
        #expect(messages(d) == [
            "[[profiles]] #1: needs a name, e.g. profile = 'Work' (skipped)",
            "[[profiles]] \"Default\": another profile has this name (skipped)",
            "[[profiles]] \"Work\": `control-socket`: applies to the whole app, so it can only be set at the top level",
            "[[profiles]] \"Work\": `font-size`: expected a number",
        ])
        #expect(file.profiles.map(\.profileName) == ["Work"])
        #expect(file.defaultProfile.controlSocket)
    }
}

@Suite struct DiagnosticTests {
    @Test func lineZeroHasNoPrefix() {
        #expect(Config.Diagnostic(line: 3, message: "x").description == "line 3: x")
        #expect(Config.Diagnostic(line: 0, message: "font missing").description == "font missing")
    }
}

@Suite struct ConfigSchemaTests {
    @Test func everySchemaSettingIsUnderstood() {
        for s in ConfigSchema.settings {
            let (file, d) = ConfigFile.parse("")
            var c = file.defaultProfile
            var diagnostics = d
            c.apply([s.key: s.example], context: "", isProfile: false, diagnostics: &diagnostics)
            #expect(diagnostics.isEmpty, "\(s.key): \(diagnostics.map(\.message))")
            if s.appWide {
                var p = Config()
                var pd: [Config.Diagnostic] = []
                p.apply([s.key: s.example], context: "", isProfile: true, diagnostics: &pd)
                #expect(pd.count == 1, "\(s.key) should be top level only")
            }
        }
        #expect(Set(ConfigSchema.settings.filter(\.appWide).map(\.key)) == Config.appWideKeys)
    }

    @Test func templateIsTheSchemaAndDocsLink() {
        #expect(Config.template() == """
        # Lite config reference https://github.com/liamnewmarch/lite#config
        #
        #:schema /Applications/Lite.app/Contents/Resources/config.schema.json


        """)
        #expect(Config.template(schemaPath: "/x.json").contains("\n#:schema /x.json\n"))
    }

    /// The README's Config section is the settings reference (the template links to it).
    @Test func readmeDocumentsEverySetting() throws {
        let readme = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("README.md")
        let text = try String(contentsOf: readme, encoding: .utf8)
        let section = try #require(text.range(of: "## Config")).upperBound
        let config = text[section...]
        for s in ConfigSchema.settings where s.key != "window-maximise" {
            #expect(config.contains("`\(s.key)`"), "README doesn't document \(s.key)")
        }
        #expect(config.contains("[[profiles]]") && config.contains("[keybind]"))
    }

    /// The app's version (Info.plist, shown in About) and `TERM_PROGRAM_VERSION` match; the build
    /// number is the version with `-N` as `.N`.
    @Test func versionMatchesInfoPlist() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let info = try #require(NSDictionary(contentsOf: plist))
        let version = try #require(AppVersion(LiteInfo.version))
        #expect(version.description == LiteInfo.version)
        #expect(info["CFBundleShortVersionString"] as? String == LiteInfo.version)
        #expect(info["CFBundleVersion"] as? String == version.buildNumber)
    }

    @Test func schemaIsValidJSONAndAsksForTOML11() throws {
        let doc = try #require(try JSONSerialization.jsonObject(with: ConfigSchema.json) as? [String: Any])
        #expect(doc["x-tombi-toml-version"] as? String == "v1.1.0")
        let props = try #require(doc["properties"] as? [String: Any])
        #expect(props["font-size"] != nil && props["profiles"] != nil)
        let profiles = try #require((props["profiles"] as? [String: Any])?["items"] as? [String: Any])
        let profileProps = try #require(profiles["properties"] as? [String: Any])
        #expect(profileProps["control-socket"] == nil && profileProps["font-size"] != nil)
    }
}
