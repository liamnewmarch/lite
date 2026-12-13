import Testing
@testable import TermCore

@Suite struct CommandMatcherTests {
    private let all = LiteCommand.all
    private func top(_ query: String, recent: [String] = []) -> [String] {
        CommandMatcher.rank(all, query: query, recent: recent).map(\.name)
    }

    @Test func fuzzy() {
        #expect(top("clr").first == "clear")
        #expect(top("CLEAR").first == "clear") // case doesn't matter
        #expect(Array(top("nt").prefix(1)) == ["new-tab"])
        #expect(top("zzz").isEmpty)
        #expect(top("reload-config").first == "reload-config") // the config name matches too
    }

    @Test func fontSizeCommandsByName() {
        // Their titles are "Increase Size"…, but the names say font.
        let names = Set(top("font").prefix(3))
        #expect(names == ["increase-font-size", "decrease-font-size", "reset-font-size"])
    }

    @Test func prefixAndWordStartsWin() {
        let a = CommandMatcher.score(query: "cl", in: "Close Tab")!
        let b = CommandMatcher.score(query: "cl", in: "Reload Clipboard")! // word start, not prefix
        let c = CommandMatcher.score(query: "cl", in: "Uncle")! // mid-word
        #expect(a > b && b > c)
        #expect(CommandMatcher.score(query: "ns", in: "Increase Size")! > CommandMatcher.score(query: "ns", in: "Unsure")!)
        #expect(CommandMatcher.score(query: "xq", in: "Clear") == nil)
    }

    @Test func emptyQueryPutsRecentFirst() {
        let ranked = top("", recent: ["quit", "clear"])
        #expect(Array(ranked.prefix(3)) == ["quit", "clear", "new-window"])
        #expect(ranked.count == all.count)
        #expect(top("") == all.map(\.name))
    }

    @Test func recentBreaksTies() {
        // "Copy" and "Clear" score the same for "c"; then the recent one, then the original order.
        #expect(CommandMatcher.score(query: "c", in: "Copy") == CommandMatcher.score(query: "c", in: "Clear"))
        #expect(CommandMatcher.rank([.copy, .clear], query: "c", recent: []) == [.copy, .clear])
        #expect(CommandMatcher.rank([.copy, .clear], query: "c", recent: ["clear"]) == [.clear, .copy])
    }
}
