import Testing
@testable import TermCore

@Suite struct CommandTests {
    private func parse(_ s: String) -> LiteCommand? { try? LiteCommand.parse(s).get() }
    private func error(_ s: String) -> String? {
        if case .failure(let e) = LiteCommand.parse(s) { return e.message }
        return nil
    }

    @Test func namesRoundTrip() {
        let commands = LiteCommand.all + [.newTab(profile: "Work"), .newWindow(profile: "SSH remote"), .selectTab(3)]
        for c in commands {
            #expect(parse(c.name) == c, "\(c.name)")
        }
        #expect(Set(LiteCommand.all.map(\.name)).count == LiteCommand.all.count)
    }

    @Test func syntax() {
        #expect(parse("New-Tab") == .newTab(profile: nil))
        #expect(parse(" clear ") == .clear)
        #expect(parse("new-tab:Work") == .newTab(profile: "Work"))
        #expect(parse("NEW-WINDOW: Work ") == .newWindow(profile: "Work"))
        #expect(parse("new-tab:Work: Prod") == .newTab(profile: "Work: Prod")) // first colon only
        #expect(parse("select-tab:8") == .selectTab(8))
        #expect(LiteCommand.newTab(profile: "Work").title == "New Tab with Profile Work")
    }

    @Test func errors() {
        #expect(error("new-tba")?.contains("did you mean new-tab?") == true)
        #expect(error("increase-fontsize")?.contains("did you mean increase-font-size?") == true)
        #expect(error("frobnicate") == "unknown command \"frobnicate\"")
        #expect(error("clear:all") == "clear doesn't take an argument")
        #expect(error("new-tab:")?.contains("expected a profile name") == true)
        #expect(error("select-tab")?.contains("needs a number") == true)
        #expect(error("select-tab:9")?.contains("1 to 8") == true)
        #expect(error("select-tab:x")?.contains("1 to 8") == true)
    }

    @Test func bindings() throws {
        let b = try KeyBinding.parse(trigger: "cmd+shift+t", action: "new-tab:Work").get()
        #expect(b.action == .command(.newTab(profile: "Work")))
        #expect(b.bytes(modes: TerminalModes()).isEmpty)
        // A bare chord still points at key:, and text that isn't one is a command error.
        if case .failure(let e) = KeyBinding.parse(trigger: "cmd+k", action: "ctrl+k") {
            #expect(e.message.contains("did you mean key:ctrl+k"))
        } else { Issue.record("a bare chord should be rejected") }
        if case .failure(let e) = KeyBinding.parse(trigger: "cmd+k", action: "clera") {
            #expect(e.message.contains("did you mean clear?"))
        } else { Issue.record("expected an error") }
    }

    @Test func profilesAreChecked() {
        let (file, d) = ConfigFile.parse("""
        profile = 'Home'
        [keybind]
        'cmd+shift+t' = 'new-tab:Work'
        'cmd+shift+n' = 'new-window:Home'
        'cmd+shift+y' = 'new-tab:Nope'

        [[profiles]]
        profile = 'Work'
        keybind = { 'cmd+shift+u' = 'new-window:Also nope', 'cmd+shift+h' = 'new-tab:Home' }
        """)
        let messages = d.map(\.message)
        #expect(messages == [
            "`keybind`: \"new-tab:Nope\": there's no profile named \"Nope\" (skipped)",
            "[[profiles]] \"Work\": `keybind`: \"new-window:Also nope\": there's no profile named \"Also nope\" (skipped)",
        ]) // the default's bad binding is reported once, not again for Work
        let actions = file.defaultProfile.keyBindings.map(\.action)
        #expect(actions == [.command(.newWindow(profile: nil)), .command(.newTab(profile: "Work"))]) // Home = default
        let work = file.profile(named: "Work").keyBindings.map(\.action)
        #expect(work.contains(.command(.newTab(profile: nil))) && work.contains(.command(.newTab(profile: "Work"))))
        #expect(!work.contains(.command(.newTab(profile: "Nope"))) && work.count == 3)
    }

    @Test func menuKeyEquivalents() {
        func eq(_ s: String) -> (String, KeyChord.Modifiers)? { KeyChord(s).map { $0.menuKeyEquivalent } }
        #expect(eq("cmd+shift+t")! == ("t", [.command, .shift]))
        #expect(eq("cmd+enter")! == ("\r", .command))
        #expect(eq("cmd+up")!.0 == "\u{F700}")
        #expect(eq("cmd+f5")!.0 == "\u{F708}")
        #expect(eq("cmd+plus")!.0 == "+")
    }
}

@Suite struct ClearTests {
    private func feed(_ e: SwiftTermEngine, _ s: String) { Array(s.utf8).withUnsafeBytes { e.feed($0) } }
    private func row(_ g: GridSnapshot, _ r: Int) -> String {
        (0..<g.cols).map { g.text(col: $0, row: r) ?? " " }.joined()
            .replacingOccurrences(of: "\0", with: " ").trimmingCharacters(in: .whitespaces)
    }

    @Test func keepsTheCursorLine() {
        let e = SwiftTermEngine(cols: 20, rows: 5, events: .init())
        feed(e, (1...12).map { "line \($0)" }.joined(separator: "\r\n") + "\r\n$ ls")
        #expect(e.viewport.maxOffset > 0)
        #expect(e.clearScrollbackAndScreen())
        var g = GridSnapshot(cols: 0, rows: 0)
        e.snapshot(into: &g)
        #expect(row(g, 0) == "$ ls")
        #expect((1..<5).allSatisfy { row(g, $0).isEmpty })
        #expect(g.cursor.row == 0 && g.cursor.col == 4)
        #expect(e.viewport.maxOffset == 0)
        feed(e, "\r\nnext") // output carries on below
        e.snapshot(into: &g)
        #expect(row(g, 1) == "next")
    }

    @Test func leavesTheAlternateScreen() {
        let e = SwiftTermEngine(cols: 20, rows: 5, events: .init())
        feed(e, "\u{1B}[?1049hfull screen")
        #expect(!e.clearScrollbackAndScreen())
    }
}
