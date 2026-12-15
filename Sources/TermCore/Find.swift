/// Find in scrollback: what's searched for, and what's found. The engine does the
/// searching (`TerminalEngine.find`); the find bar keeps the query and the current match.

/// A search: plain text, with "smart case" (case matters only when the text has a capital).
public struct FindQuery: Sendable, Equatable {
    public var text: String
    public var caseSensitive: Bool

    public init(_ text: String) {
        self.text = text
        caseSensitive = text.contains { $0.isUppercase }
    }

    public var isEmpty: Bool { text.isEmpty }
}

public enum FindDirection: Sendable {
    /// Toward older output (Shift-Return, Shift-Cmd-G).
    case up
    /// Toward newer output (Return, Cmd-G), as in Terminal.app.
    case down
}

/// One match: its first cell (absolute row, see `Viewport`) and its length in cells,
/// counted along the line (a match can continue onto the next row when the line wraps).
public struct FindMatch: Sendable, Equatable {
    public var start: GridPoint
    public var length: Int
    /// Whether it was found on the alternate screen (which has its own rows).
    public var alternateScreen: Bool

    public init(start: GridPoint, length: Int, alternateScreen: Bool = false) {
        self.start = start; self.length = length; self.alternateScreen = alternateScreen
    }
}

/// "3 of 27": `index` is 1-based (0 when the current match isn't among the counted ones).
public struct FindSummary: Sendable, Equatable {
    public var index: Int
    public var total: Int
    /// There are more than `total` matches (counting stops at `FindSummary.limit`).
    public var capped: Bool

    public static let limit = 1000
    public static let none = FindSummary(index: 0, total: 0, capped: false)

    public init(index: Int, total: Int, capped: Bool) {
        self.index = index; self.total = total; self.capped = capped
    }

    /// The panel's text: "3 of 27", "3 of 1000+", "27" (no current), "No matches".
    public var label: String {
        guard total > 0 else { return "No matches" }
        let count = capped ? "\(total)+" : "\(total)"
        return index > 0 ? "\(index) of \(count)" : count
    }
}

/// Matched cells on one visible row, for drawing. `isCurrent` marks the current match.
public struct FindHighlight: Sendable, Hashable {
    public var row: Int
    public var cols: Range<Int>
    public var isCurrent: Bool

    public init(row: Int, cols: Range<Int>, isCurrent: Bool) {
        self.row = row; self.cols = cols; self.isCurrent = isCurrent
    }
}
