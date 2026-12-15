import Foundation
import Testing
@testable import TermCore

@Suite struct FindQueryTests {
    @Test func smartCase() {
        #expect(!FindQuery("foo").caseSensitive)
        #expect(FindQuery("Foo").caseSensitive)
        #expect(FindQuery("FOO").caseSensitive)
        #expect(!FindQuery("42 -> {}").caseSensitive)
        #expect(FindQuery("").isEmpty)
    }

    @Test func summaryLabel() {
        #expect(FindSummary(index: 3, total: 27, capped: false).label == "3 of 27")
        #expect(FindSummary(index: 3, total: 1000, capped: true).label == "3 of 1000+")
        #expect(FindSummary(index: 0, total: 27, capped: false).label == "27")
        #expect(FindSummary.none.label == "No matches")
    }
}

@Suite struct FindEngineTests {
    private func feed(_ e: SwiftTermEngine, _ s: String) { Array(s.utf8).withUnsafeBytes { e.feed($0) } }

    /// 40 lines "line 1" … "line 40" on a 20×5 screen: lines 36–40 visible, 1–35 in scrollback.
    private func engine() -> SwiftTermEngine {
        let e = SwiftTermEngine(cols: 20, rows: 5, events: .init())
        feed(e, (1...40).map { "line \($0)" }.joined(separator: "\r\n"))
        return e
    }

    private func text(_ e: SwiftTermEngine, _ m: FindMatch) -> String {
        e.text(from: m.start, to: GridPoint(row: m.start.row, col: m.start.col + m.length - 1))
    }

    @Test func upFromTheBottomFindsTheNewestFirst() throws {
        let e = engine()
        let q = FindQuery("line 3")
        let first = try #require(e.find(q, direction: .up, from: nil))
        #expect(text(e, first) == "line 3")
        // The newest "line 3…" is line 39, on the screen's fourth row.
        #expect(first.start.row == e.viewport.topRow + 3)
        let second = try #require(e.find(q, direction: .up, from: first))
        #expect(second.start.row == first.start.row - 1) // line 38
        let back = try #require(e.find(q, direction: .down, from: second))
        #expect(back == first)
    }

    /// Typing (down from nothing) selects the first match in the scrollback, like Terminal.app,
    /// even with the view at the bottom.
    @Test func downFromNothingFindsTheFirstInTheScrollback() throws {
        let e = engine()
        let m = try #require(e.find(FindQuery("line 3"), direction: .down, from: nil, inclusive: true))
        #expect(m.start.row == e.viewport.firstRow + 2) // line 3
        #expect(e.viewport.offset > 0) // scrolled back to show it
        let next = try #require(e.find(FindQuery("line 3"), direction: .down, from: m))
        #expect(next.start.row == m.start.row + 27) // line 30
    }

    @Test func wrapsAround() throws {
        let e = engine()
        let q = FindQuery("line 40")
        let only = try #require(e.find(q, direction: .up, from: nil))
        #expect(e.find(q, direction: .up, from: only) == only)
        #expect(e.find(q, direction: .down, from: only) == only)
    }

    @Test func scrollsToAMatchOutOfView() throws {
        let e = engine()
        let m = try #require(e.find(FindQuery("line 2"), direction: .up, from: nil)) // line 29: off screen
        let v = e.viewport
        #expect(v.offset > 0)
        #expect(m.start.row >= v.topRow && m.start.row < v.topRow + 5)
    }

    @Test func smartCaseMatching() {
        let e = engine()
        #expect(e.find(FindQuery("LINE"), direction: .up, from: nil) == nil)
        #expect(e.find(FindQuery("LiNe"), direction: .up, from: nil) == nil)
        #expect(e.find(FindQuery("lInE".lowercased()), direction: .up, from: nil) != nil)
    }

    @Test func summaryCountsAndLocates() throws {
        let e = engine()
        let q = FindQuery("line 1") // 1, 10–19
        let m = try #require(e.find(q, direction: .up, from: nil)) // line 19, the last one
        let s = e.findSummary(q, current: m)
        #expect(s.total == 11 && !s.capped)
        #expect(s.index == 11)
        #expect(e.findSummary(FindQuery("nothing"), current: nil) == .none)
    }

    @Test func survivesMoreOutput() throws {
        let e = engine()
        let q = FindQuery("line 37")
        let m = try #require(e.find(q, direction: .up, from: nil))
        feed(e, "\r\nmore\r\nand more")
        // Absolute rows don't move; the same match is found and counted after the output.
        #expect(e.find(q, direction: .up, from: m) == m)
        #expect(e.findSummary(q, current: m).index == 1)
    }

    @Test func matchAcrossASoftWrap() throws {
        let e = SwiftTermEngine(cols: 10, rows: 5, events: .init())
        feed(e, "abcdefgh needle here")
        let m = try #require(e.find(FindQuery("needle"), direction: .up, from: nil))
        #expect(m.start == GridPoint(row: e.viewport.topRow, col: 9))
        #expect(m.length == 6)
        let h = e.findHighlights(FindQuery("needle"), current: m)
        #expect(h == [FindHighlight(row: 0, cols: 9..<10, isCurrent: true),
                      FindHighlight(row: 1, cols: 0..<5, isCurrent: true)])
    }

    @Test func highlightsOnlyTheVisibleRows() throws {
        let e = engine()
        let q = FindQuery("line 3")
        let m = try #require(e.find(q, direction: .up, from: nil)) // line 39
        let h = e.findHighlights(q, current: m)
        // Visible: lines 36–40, of which 36–39 match.
        #expect(h.map(\.row) == [0, 1, 2, 3])
        #expect(h.allSatisfy { $0.cols == 0..<6 })
        #expect(h.filter(\.isCurrent).map(\.row) == [3])
    }

    @Test func alternateScreenHasItsOwnMatches() throws {
        let e = engine()
        let q = FindQuery("line")
        let m = try #require(e.find(q, direction: .up, from: nil))
        feed(e, "\u{1B}[?1049h\u{1B}[Hline A\r\nline B")
        #expect(e.findSummary(q, current: nil).total == 2)
        // The old match was on the other screen, so the search starts over from the bottom.
        let alt = try #require(e.find(q, direction: .up, from: m))
        #expect(alt.alternateScreen)
        #expect(text(e, alt) == "line")
        #expect(e.findSummary(q, current: alt).index == 2)
    }

    /// Past `FindSummary.limit` matches, stepping uses SwiftTerm's own search instead of the list.
    @Test func manyMatchesStillStep() throws {
        let e = SwiftTermEngine(cols: 20, rows: 5, scrollback: 2000, events: .init())
        feed(e, (1...1200).map { "hit \($0)" }.joined(separator: "\r\n"))
        let q = FindQuery("hit")
        let s = e.findSummary(q, current: nil)
        #expect(s.total == FindSummary.limit && s.capped)
        let a = try #require(e.find(q, direction: .up, from: nil))
        let b = try #require(e.find(q, direction: .up, from: a))
        #expect(b.start.row == a.start.row - 1)
        #expect(e.find(q, direction: .down, from: b) == a)
        #expect(e.find(q, direction: .up, from: a, inclusive: true) == a)
        #expect(e.find(q, direction: .up, from: a) == b)
        // Down from the last line wraps to the first.
        let first = try #require(e.find(q, direction: .down, from: a))
        #expect(first.start.row == e.viewport.firstRow)
    }

    @Test func emptyQueryFindsNothing() {
        let e = engine()
        #expect(e.find(FindQuery(""), direction: .up, from: nil) == nil)
        #expect(e.findHighlights(FindQuery(""), current: nil).isEmpty)
    }

    @Test func typingKeepsTheMatchSteppingMovesOn() throws {
        let e = engine()
        let m = try #require(e.find(FindQuery("line 3"), direction: .up, from: nil)) // line 39
        // Typing (inclusive): "line 39" still matches at the same place, so it stays,
        // even when the text is typed again unchanged.
        let typed = try #require(e.find(FindQuery("line 39"), direction: .up, from: m, inclusive: true))
        #expect(typed.start == m.start)
        #expect(e.find(FindQuery("line 39"), direction: .up, from: typed, inclusive: true)?.start == m.start)
        // Stepping moves on, also right after endFind (the bar closed and reopened).
        e.endFind()
        #expect(e.find(FindQuery("line 3"), direction: .up, from: m)?.start.row == m.start.row - 1)
    }
}

@Suite struct FindCommandTests {
    @Test func names() {
        for c in [LiteCommand.find, .findNext, .findPrevious, .useSelectionForFind] {
            #expect(LiteCommand.all.contains(c))
            #expect(LiteCommand.parse(c.name) == .success(c))
        }
        #expect(LiteCommand.find.name == "find")
        #expect(LiteCommand.useSelectionForFind.name == "use-selection-for-find")
    }
}
