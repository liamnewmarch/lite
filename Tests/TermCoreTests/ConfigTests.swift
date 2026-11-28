import Foundation
import Testing
@testable import TermCore

@Suite struct ConfigTests {
    @Test func emptyIsDefaults() {
        let (c, d) = Config.parse("")
        #expect(c == Config())
        #expect(d.isEmpty)
    }

    @Test func templateParsesToDefaults() {
        let (c, d) = Config.parse(Config.template)
        #expect(d.isEmpty)
        #expect(c == Config())
    }

    @Test func parsesValues() {
        let (c, d) = Config.parse("""
        # comment
        font-family = "JetBrains Mono"
        font-size = 14.5
        background = #101010
        foreground = c0c0c0
        palette = 1=#ff0000
        palette = 15 = #ffffff
        option-as-meta = left
        scrollback-limit = 5000
        cursor-style = bar
        cursor-blink = true
        quit-after-last-window-closed = yes
        """)
        #expect(d.isEmpty)
        #expect(c.fontFamily == "JetBrains Mono")
        #expect(c.fontSize == 14.5)
        #expect(c.palette.background == RGB(hex: 0x101010))
        #expect(c.palette.foreground == RGB(hex: 0xC0C0C0))
        #expect(c.palette.indexed[1] == RGB(hex: 0xFF0000))
        #expect(c.palette.indexed[15] == RGB(hex: 0xFFFFFF))
        #expect(c.palette.indexed[196] == RGB(255, 0, 0)) // cube untouched
        #expect(c.optionAsMeta == .left)
        #expect(c.scrollbackLimit == 5000)
        #expect(c.cursorStyle == .bar && c.cursorBlink)
        #expect(c.quitAfterLastWindowClosed)
    }

    @Test func reportsErrorsWithLineNumbersAndKeepsGoing() {
        let (c, d) = Config.parse("""
        font-size = huge
        nonsense
        background = #12345
        colour = red
        palette = 16=#000000
        font-size = 15
        """)
        #expect(d.map(\.line) == [1, 2, 3, 4, 5])
        #expect(c.fontSize == 15)
        #expect(c.palette.background == Palette.default.background)
    }

    @Test func windowPadding() {
        #expect(Config().windowPaddingPoints == nil)
        #expect(Config.parse("window-padding = 12").0.windowPaddingPoints == 12)
        // em follows font-size, whichever order the keys come in.
        let (c, d) = Config.parse("window-padding = 1.5em\nfont-size = 14")
        #expect(d.isEmpty)
        #expect(c.windowPadding == .em(1.5) && c.windowPaddingPoints == 21)
        let (_, bad) = Config.parse("window-padding = wide\nwindow-padding = -1\nwindow-padding = 20em")
        #expect(bad.map(\.line) == [1, 2, 3])
    }

    @Test func command() {
        #expect(Config().command == nil)
        let (c, d) = Config.parse(#"command = /bin/sh -c "echo 'hi there'" x\ y"#)
        #expect(d.isEmpty)
        #expect(c.command == ["/bin/sh", "-c", "echo 'hi there'", "x y"])
        let (_, bad) = Config.parse("command = fish\ncommand = /nonexistent/shell\ncommand = /bin/sh 'oops")
        #expect(bad.map(\.line) == [1, 2, 3])
    }

    @Test func splitCommand() {
        #expect(Config.splitCommand("  a  b\tc ") == ["a", "b", "c"])
        #expect(Config.splitCommand(#"a "" 'b c' "d\"e" f\ g"#) == ["a", "", "b c", #"d"e"#, "f g"])
        #expect(Config.splitCommand("'unterminated") == nil)
    }

    @Test func windowSize() {
        let (c, d) = Config.parse("window-width = 100\nwindow-height = 30\nwindow-maximise = yes")
        #expect(d.isEmpty)
        #expect(c.windowWidth == 100 && c.windowHeight == 30 && c.windowMaximize)
        #expect(Config().windowWidth == nil && !Config().windowMaximize)
        let (_, bad) = Config.parse("window-width = 5\nwindow-height = tall\nwindow-maximize = maybe")
        #expect(bad.map(\.line) == [1, 2, 3])
    }

    @Test func xdgConfigHome() {
        #expect(Config.directory(environment: ["XDG_CONFIG_HOME": "/tmp/x"]).path == "/tmp/x/lite")
        #expect(Config.directory(environment: [:]).path.hasSuffix("/.config/lite"))
    }
}

@Suite struct DiagnosticTests {
    @Test func lineZeroHasNoPrefix() {
        #expect(Config.Diagnostic(line: 3, message: "x").description == "line 3: x")
        #expect(Config.Diagnostic(line: 0, message: "font missing").description == "font missing")
    }
}
