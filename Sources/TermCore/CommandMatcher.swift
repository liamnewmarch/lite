import Foundation

/// Fuzzy matching for the command palette: the query's characters must appear in order
/// (case-insensitive) in a command's title ("Increase Size") or config name
/// ("increase-font-size"), so `clr` finds Clear and `font` the font size commands.
public enum CommandMatcher {
    /// How well `query` matches `text`, higher is better; nil if it doesn't.
    ///
    /// Each matched character scores 1, plus 5 at a word start (the beginning, or after a
    /// space, `-` or `…`) and 3 when it follows the previous match directly. A match starting
    /// at the very beginning gets 10 more, and shorter texts win ties (closer matches).
    public static func score(query: String, in text: String) -> Int? {
        let q = Array(query.lowercased().filter { !$0.isWhitespace })
        guard !q.isEmpty else { return 0 }
        let t = Array(text.lowercased())
        // Try each place the first character occurs and keep the best ("ns" in "Increase Size"
        // scores higher from the word start S than from the n in "Increase").
        var best: Int?
        for start in t.indices where t[start] == q[0] {
            guard let s = scoreFrom(start, q, t) else { continue }
            best = max(best ?? .min, s)
        }
        return best.map { $0 - t.count / 8 }
    }

    private static func isWordStart(_ t: [Character], _ i: Int) -> Bool {
        i == 0 || t[i - 1] == " " || t[i - 1] == "-" || t[i - 1] == "…"
    }

    /// Matches `q` in `t` with `q[0]` at `start`; each later character goes to the next word
    /// start that has it if that comes before the text runs out, else the next occurrence.
    private static func scoreFrom(_ start: Int, _ q: [Character], _ t: [Character]) -> Int? {
        var score = 1 + (isWordStart(t, start) ? 5 : 0) + (start == 0 ? 10 : 0)
        var last = start
        for c in q.dropFirst() {
            var i = last + 1
            while i < t.count && t[i] != c { i += 1 }
            guard i < t.count else { return nil }
            // Directly after the last match beats a word start further on; otherwise prefer
            // a word start with this character, if there is one.
            if i != last + 1, let w = (i..<t.count).first(where: { t[$0] == c && isWordStart(t, $0) }) { i = w }
            score += 1 + (isWordStart(t, i) ? 5 : 0) + (i == last + 1 ? 3 : 0)
            last = i
        }
        return score
    }

    /// `commands` ordered for the palette. With a query: the matches, best first (title or
    /// name, whichever scores higher), ties going to the more recent, then the original order.
    /// Without one: the recent commands (most recent first), then the others in order.
    /// `recent` holds command names, most recent first.
    public static func rank(_ commands: [LiteCommand], query: String, recent: [String]) -> [LiteCommand] {
        let recency = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let order = Dictionary(commands.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        func recentRank(_ c: LiteCommand) -> Int { recency[c.name] ?? Int.max }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return commands.sorted { (recentRank($0), order[$0.name]!) < (recentRank($1), order[$1.name]!) }
        }
        let scored: [(LiteCommand, Int)] = commands.compactMap { c in
            let s = [score(query: trimmed, in: c.title), score(query: trimmed, in: c.name)].compactMap { $0 }.max()
            return s.map { (c, $0) }
        }
        return scored.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            return (recentRank(a.0), order[a.0.name]!) < (recentRank(b.0), order[b.0.name]!)
        }.map(\.0)
    }
}
