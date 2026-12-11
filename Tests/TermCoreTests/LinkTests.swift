import Foundation
import Testing
@testable import TermCore

/// One cell per character.
private func cells(_ s: String) -> [String] { s.map(String.init) }

/// The URL found when clicking the first occurrence of `at` in `line`.
private func url(_ line: String, at needle: String) -> String? {
    let c = cells(line)
    let index = line.distance(from: line.startIndex, to: line.range(of: needle)!.lowerBound)
    return LinkDetector.url(in: c, at: index).map { c[$0].joined() }
}

private func path(_ line: String, at needle: String) -> (path: String, line: Int?, column: Int?, text: String)? {
    let c = cells(line)
    let index = line.distance(from: line.startIndex, to: line.range(of: needle)!.lowerBound)
    return LinkDetector.path(in: c, at: index).map { ($0.path, $0.line, $0.column, c[$0.range].joined()) }
}

@Suite struct LinkDetectorTests {
    @Test func urls() {
        #expect(url("open https://example.com/a?b=c#d now", at: "example") == "https://example.com/a?b=c#d")
        #expect(url("see https://example.com/x.", at: "x.") == "https://example.com/x")
        #expect(url("https://example.org/a, and", at: "org") == "https://example.org/a")
        #expect(url("(see https://example.org/a_(b))", at: "a_") == "https://example.org/a_(b)")
        #expect(url("[https://example.com/]", at: "https") == "https://example.com/")
        #expect(url("\"https://example.com/q\"", at: "q") == "https://example.com/q")
        #expect(url("mail mailto:someone@example.com.", at: "someone") == "mailto:someone@example.com")
        #expect(url("ssh://example.org", at: "ssh") == "ssh://example.org")
        #expect(url("x-app+v1.2://open/1", at: "open") == "x-app+v1.2://open/1")
    }

    @Test func notURLs() {
        #expect(url("plain words here", at: "words") == nil)
        #expect(url("foo:bar baz", at: "foo") == nil)
        #expect(url("https:// nothing", at: "https") == nil)
        #expect(url("go to https://example.com/ now", at: "now") == nil)
        #expect(url("go to https://example.com/ now", at: "go") == nil)
        #expect(url("1://x", at: "1") == nil) // a scheme starts with a letter
    }

    @Test func wideCharactersBeforeAndUnder() {
        // 日本 are wide: each is a lead cell plus a "" trailer.
        let c = ["日", "", "本", "", " ", "h", "t", "t", "p", "s", ":", "/", "/", "e", ".", "o", "r", "g"]
        let r = LinkDetector.url(in: c, at: 15)
        #expect(r == 5..<18)
        #expect(LinkDetector.url(in: c, at: 1) == nil) // a click on a wide trailer belongs to 日
    }

    @Test func paths() {
        let a = path("Sources/Lite/AppDelegate.swift:239: error", at: "Lite")
        #expect(a?.path == "Sources/Lite/AppDelegate.swift" && a?.line == 239 && a?.column == nil)
        #expect(a?.text == "Sources/Lite/AppDelegate.swift:239")
        let b = path("./a.swift:12:5", at: "a.swift")
        #expect(b?.path == "./a.swift" && b?.line == 12 && b?.column == 5)
        let c = path("at foo.swift(12,5): warning", at: "foo")
        #expect(c?.path == "foo.swift" && c?.line == 12 && c?.column == 5)
        let d = path("a.swift:3:1: error: x", at: "a.swift")
        #expect(d?.path == "a.swift" && d?.line == 3 && d?.column == 1 && d?.text == "a.swift:3:1")
        // grep -n: the matched text follows the line number without a space.
        let g = path("Sources/TermCore/Link.swift:190:/// `AppDelegate`", at: "Link")
        #expect(g?.path == "Sources/TermCore/Link.swift" && g?.line == 190 && g?.text == "Sources/TermCore/Link.swift:190")
        let g2 = path("a.swift:3:1:x=1", at: "a.swift")
        #expect(g2?.path == "a.swift" && g2?.line == 3 && g2?.column == 1 && g2?.text == "a.swift:3:1")
        #expect(path("Sources/TermCore/Link.swift:190:///", at: "///") == nil) // the text, not the link
        #expect(path("edit ~/notes.txt", at: "notes")?.path == "~/notes.txt")
        #expect(path("in /usr/bin/env.", at: "env")?.path == "/usr/bin/env")
        #expect(path("../x/y,", at: "x")?.path == "../x/y")
        #expect(path("'src/main.swift'", at: "main")?.path == "src/main.swift")
    }

    @Test func notPaths() {
        #expect(path("plain words", at: "plain") == nil)
        #expect(path("at 10:30 today", at: "10") == nil)
        #expect(path("ratio 1:2:3", at: "1") == nil)
        #expect(path("https://example.com/a", at: "example") == nil)
        #expect(path("README.md is here", at: "README") == nil) // no slash, no line: too many false hits
    }

    @Test func resolve() {
        #expect(LinkDetector.resolve("~/notes.txt", cwd: nil, home: "/Users/me") == "/Users/me/notes.txt")
        #expect(LinkDetector.resolve("/abs/path", cwd: "/x", home: "/Users/me") == "/abs/path")
        #expect(LinkDetector.resolve("src/a.swift", cwd: "/proj", home: "/h") == "/proj/src/a.swift")
        #expect(LinkDetector.resolve("../x", cwd: "/proj/sub", home: "/h") == "/proj/x")
        #expect(LinkDetector.resolve("./a", cwd: "/proj", home: "/h") == "/proj/a")
        #expect(LinkDetector.resolve("a", cwd: nil, home: "/h") == nil)
    }

    @Test func candidateToLink() {
        let line = "error in src/a.swift:7 and https://example.com/x"
        let c = cells(line)
        let points = c.indices.map { GridPoint(row: 100 + $0 / 20, col: $0 % 20) } // wraps every 20
        func link(at needle: String, exists: Bool = true) -> TerminalLink? {
            let i = line.distance(from: line.startIndex, to: line.range(of: needle)!.lowerBound)
            return LinkCandidate.text(cells: c, points: points, index: i)
                .link(cwd: { "/proj" }, home: "/h", fileExists: { _ in exists })
        }
        let file = link(at: "a.swift")
        #expect(file?.target == .file(path: "/proj/src/a.swift", line: 7, column: nil))
        #expect(file?.start == GridPoint(row: 100, col: 9) && file?.end == GridPoint(row: 101, col: 1))
        #expect(link(at: "a.swift", exists: false) == nil)
        let web = link(at: "example")
        #expect(web?.target == .url("https://example.com/x"))
        #expect(web?.end == GridPoint(row: 102, col: 7))
        #expect(link(at: "error") == nil)
    }

    @Test func relativePathsOnlyWhereTheDirectoryIsKnown() {
        #expect(LinkDetector.resolvesRelativePaths(whileRunning: nil))      // the shell
        #expect(LinkDetector.resolvesRelativePaths(whileRunning: "vim"))
        #expect(LinkDetector.resolvesRelativePaths(whileRunning: "make"))
        for p in ["tmux", "screen", "ssh", "mosh-client", "zellij"] {
            #expect(!LinkDetector.resolvesRelativePaths(whileRunning: p))
        }
        // With no directory, relative paths aren't links but absolute and ~/ ones are.
        let line = "src/a.swift:3 /abs/b.swift ~/c.txt"
        let c = cells(line)
        let points = c.indices.map { GridPoint(row: 0, col: $0) }
        func link(at needle: String) -> TerminalLink? {
            let i = line.distance(from: line.startIndex, to: line.range(of: needle)!.lowerBound)
            return LinkCandidate.text(cells: c, points: points, index: i)
                .link(cwd: { nil }, home: "/h", fileExists: { _ in true })
        }
        #expect(link(at: "src") == nil)
        #expect(link(at: "abs")?.target == .file(path: "/abs/b.swift", line: nil, column: nil))
        #expect(link(at: "c.txt")?.target == .file(path: "/h/c.txt", line: nil, column: nil))
    }
}

@Suite struct EditorCommandTests {
    @Test func withoutALine() {
        #expect(EditorCommand.shell(path: "/a b/c'd.toml") == "exec ${EDITOR:-vi} '/a b/c'\\''d.toml'")
    }

    /// Runs the generated command with `exec` swapped for `echo`, as each editor.
    private func run(_ editor: String, line: Int, column: Int?) throws -> String {
        let command = EditorCommand.shell(path: "/p/a.swift", line: line, column: column)
            .replacingOccurrences(of: "exec $e", with: "echo $e")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        p.environment = ["EDITOR": editor]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func lineNumbersPerEditor() throws {
        #expect(try run("hx", line: 12, column: 5) == "hx /p/a.swift:12:5")
        #expect(try run("/opt/homebrew/bin/nvim", line: 12, column: 5) == "/opt/homebrew/bin/nvim +12 /p/a.swift")
        #expect(try run("vi", line: 3, column: nil) == "vi +3 /p/a.swift")
        #expect(try run("code --wait", line: 12, column: nil) == "code --wait -g /p/a.swift:12")
        #expect(try run("micro", line: 1, column: 2) == "micro /p/a.swift:1:2")
    }
}

@Suite struct EngineLinkTests {
    private func feed(_ engine: SwiftTermEngine, _ s: String) {
        Array(s.utf8).withUnsafeBytes { engine.feed($0) }
    }

    @Test func softWrappedURL() {
        let e = SwiftTermEngine(cols: 20, rows: 5, events: TerminalEngineEvents())
        feed(e, "go https://example.com/a/long/path ok")
        let top = e.viewport.topRow
        for click in [GridPoint(row: top, col: 5), GridPoint(row: top + 1, col: 3)] {
            let link = e.linkCandidate(at: click)?.link(cwd: { nil }, fileExists: { _ in false })
            #expect(link?.target == .url("https://example.com/a/long/path"))
            #expect(link?.start == GridPoint(row: top, col: 3))
            #expect(link?.end == GridPoint(row: top + 1, col: 13))
        }
    }

    @Test func osc8Hyperlink() {
        let e = SwiftTermEngine(cols: 40, rows: 5, events: TerminalEngineEvents())
        feed(e, "see \u{1B}]8;;https://example.com/\u{07}LINK TEXT\u{1B}]8;;\u{07} after")
        let top = e.viewport.topRow
        let link = e.linkCandidate(at: GridPoint(row: top, col: 10))?.link(cwd: { nil }, fileExists: { _ in false })
        #expect(link?.target == .url("https://example.com/"))
        #expect(link?.start == GridPoint(row: top, col: 4) && link?.end == GridPoint(row: top, col: 12))
        // Outside the link: plain text, no URL.
        #expect(e.linkCandidate(at: GridPoint(row: top, col: 15))?.link(cwd: { nil }, fileExists: { _ in false }) == nil)
    }

    @Test func osc8WithParams() {
        let e = SwiftTermEngine(cols: 40, rows: 5, events: TerminalEngineEvents())
        feed(e, "\u{1B}]8;id=7;https://example.org/p\u{1B}\\here\u{1B}]8;;\u{1B}\\")
        let top = e.viewport.topRow
        let link = e.linkCandidate(at: GridPoint(row: top, col: 1))?.link(cwd: { nil }, fileExists: { _ in false })
        #expect(link?.target == .url("https://example.org/p"))
        #expect(link?.end == GridPoint(row: top, col: 3))
    }
}
