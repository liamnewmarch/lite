import Foundation

/// A link in the terminal: what Cmd-click opens, and the cells Cmd-hover underlines.
public struct TerminalLink: Sendable, Equatable {
    public enum Target: Sendable, Equatable {
        /// Any scheme (handed to macOS as is), from the text or an OSC 8 hyperlink.
        case url(String)
        /// An existing file or directory (absolute path), with an optional `:line[:col]`.
        case file(path: String, line: Int?, column: Int?)
    }

    public var target: Target
    /// First and last cell (inclusive, absolute rows, like `TextSelection`).
    public var start: GridPoint
    public var end: GridPoint

    public init(target: Target, start: GridPoint, end: GridPoint) {
        self.target = target
        self.start = start
        self.end = end
    }

    public func contains(_ p: GridPoint) -> Bool { start <= p && p <= end }
}

/// What the engine finds under a cell, before any filesystem checks (which happen
/// outside the terminal lock): an OSC 8 hyperlink, or the logical line of text around it.
public enum LinkCandidate: Sendable, Equatable {
    /// Rows of one logical line searched each way, so a huge unwrapped line (e.g. minified
    /// JSON) can't stall the main thread on every mouse move.
    public static let maxRows = 20

    case hyperlink(url: String, start: GridPoint, end: GridPoint)
    /// One logical line (soft-wrapped rows joined): its cells ("" for the second half of a
    /// wide character), where each cell is, and the index of the cell asked about.
    case text(cells: [String], points: [GridPoint], index: Int)

    /// The link this is, if any. `cwd` is only asked for when a relative path needs it.
    public func link(cwd: () -> String?, home: String = NSHomeDirectory(),
                     fileExists: (String) -> Bool) -> TerminalLink? {
        switch self {
        case .hyperlink(let url, let start, let end):
            return TerminalLink(target: .url(url), start: start, end: end)
        case .text(let cells, let points, let index):
            guard points.count == cells.count, cells.indices.contains(index) else { return nil }
            if let r = LinkDetector.url(in: cells, at: index) {
                let url = cells[r].joined()
                return TerminalLink(target: .url(url), start: points[r.lowerBound], end: points[r.upperBound - 1])
            }
            guard let p = LinkDetector.path(in: cells, at: index),
                  let path = LinkDetector.resolve(p.path, cwd: p.path.hasPrefix("/") || p.path.hasPrefix("~") ? nil : cwd(),
                                                  home: home),
                  fileExists(path) else { return nil }
            return TerminalLink(target: .file(path: path, line: p.line, column: p.column),
                                start: points[p.range.lowerBound], end: points[p.range.upperBound - 1])
        }
    }
}

/// Finds URLs and file paths in a line of terminal cells. Pure, so it's unit-tested.
///
/// Works on cells rather than a `String` so ranges map straight back to the grid: each
/// cell is one character, and "" (the second half of a wide character) belongs to the one
/// before it.
public enum LinkDetector {
    /// Characters that end a URL or path token.
    private static func isDelimiter(_ s: String) -> Bool {
        guard let c = s.first else { return false } // "" = wide trailer, part of its character
        return c.isWhitespace || "<>\"'`".contains(c)
    }

    /// The token (run of non-delimiter cells) around `index`.
    private static func token(in cells: [String], at index: Int, delimiter: (String) -> Bool) -> Range<Int>? {
        guard cells.indices.contains(index) else { return nil }
        var i = index
        while i > 0 && cells[i].isEmpty { i -= 1 } // a wide trailer → its lead cell
        guard !delimiter(cells[i]) else { return nil }
        var lo = i, hi = i + 1
        while lo > 0 && !delimiter(cells[lo - 1]) { lo -= 1 }
        while hi < cells.count && !delimiter(cells[hi]) { hi += 1 }
        return lo..<hi
    }

    private static func isSchemeChar(_ s: String) -> Bool {
        guard s.count == 1, let c = s.first, c.isASCII else { return false }
        return c.isLetter || c.isNumber || "+.-".contains(c)
    }

    /// The URL (`scheme://…` or `mailto:…`) covering `index`, as a range of cells.
    public static func url(in cells: [String], at index: Int) -> Range<Int>? {
        guard let tok = token(in: cells, at: index, delimiter: isDelimiter) else { return nil }
        // Where URLs start in the token: a scheme before "://", or "mailto:".
        var starts: [(start: Int, bodyStart: Int)] = []
        var i = tok.lowerBound
        while i < tok.upperBound {
            if i + 2 < tok.upperBound, cells[i] == ":", cells[i + 1] == "/", cells[i + 2] == "/" {
                var s = i
                while s > tok.lowerBound && isSchemeChar(cells[s - 1]) { s -= 1 }
                while s < i && !(cells[s].first?.isLetter ?? false) { s += 1 } // must start with a letter
                if s < i { starts.append((s, i + 3)) }
                i += 3
                continue
            }
            if i + 7 <= tok.upperBound, cells[i..<i + 7].joined().lowercased() == "mailto:",
               i == tok.lowerBound || !isSchemeChar(cells[i - 1]) {
                starts.append((i, i + 7))
                i += 7
                continue
            }
            i += 1
        }
        // The last URL starting at or before the click, running to the next one (or the token's end).
        guard let n = starts.lastIndex(where: { $0.start <= index }) else { return nil }
        let start = starts[n].start
        var end = n + 1 < starts.count ? starts[n + 1].start : tok.upperBound
        end = trimTrailing(cells, start..<end)
        var lead = index
        while lead > 0 && cells[lead].isEmpty { lead -= 1 }
        guard end > starts[n].bodyStart, lead < end else { return nil }
        return start..<end
    }

    /// Drops trailing punctuation that's usually prose, not part of the link: `.,;:!?`,
    /// quotes, and closing brackets that have no opening partner inside the range (so
    /// `(see https://example.com/a_(b))` keeps `_(b)` but not the last `)`).
    private static func trimTrailing(_ cells: [String], _ r: Range<Int>, alsoColon: Bool = true) -> Int {
        var end = r.upperBound
        while end > r.lowerBound {
            let last = cells[end - 1]
            if [".", ",", ";", "!", "?", "'", "\""].contains(last) || (alsoColon && last == ":") {
                end -= 1
                continue
            }
            if let open = [")": "(", "]": "[", "}": "{"][last] {
                let span = cells[r.lowerBound..<end]
                if span.filter({ $0 == last }).count > span.filter({ $0 == open }).count {
                    end -= 1
                    continue
                }
            }
            break
        }
        return end
    }

    /// A file path covering `index`: `/abs`, `~/x`, `./x`, `../x`, anything with a `/`, or a
    /// name followed by a line number. `:line[:col]` and `(line[,col])` suffixes are split off.
    /// Whether it exists is the caller's business (see `resolve`).
    public static func path(in cells: [String], at index: Int)
        -> (range: Range<Int>, path: String, line: Int?, column: Int?)? {
        guard let tok = token(in: cells, at: index, delimiter: isDelimiter) else { return nil }
        var lo = tok.lowerBound
        while lo < tok.upperBound && ["(", "[", "{"].contains(cells[lo]) { lo += 1 }
        var hi = trimTrailing(cells, lo..<tok.upperBound)
        guard lo < hi else { return nil }
        let text = cells[lo..<hi].joined()

        var path = Substring(text)
        var line: Int?, column: Int?
        if let m = path.wholeMatch(of: #/(.+?)\((\d+)(?:,\s?(\d+))?\)/#) {
            path = m.1; line = Int(m.2); column = m.3.flatMap { Int($0) }
        } else if let m = path.wholeMatch(of: #/(.+?):(\d+)(?::(\d+))?/#) {
            path = m.1; line = Int(m.2); column = m.3.flatMap { Int($0) }
        } else if let m = path.prefixMatch(of: #/(.+?):(\d+)(?::(\d+))?(?=:)/#) {
            // `grep -n` output: `path:line:text` with no space before the text. The link ends
            // at the line number.
            path = m.1; line = Int(m.2); column = m.3.flatMap { Int($0) }
            let length = text.distance(from: text.startIndex, to: m.range.upperBound)
            var counted = 0
            hi = lo
            while hi < tok.upperBound && counted < length { counted += cells[hi].count; hi += 1 }
            while hi < tok.upperBound && cells[hi].isEmpty { hi += 1 } // a wide character's trailer
        }
        var lead = index
        while lead > 0 && cells[lead].isEmpty { lead -= 1 }
        guard (lo..<hi).contains(lead) else { return nil }
        guard !path.contains("://") else { return nil } // a URL (grep's `x:12:///` is fine)
        let looksLikePath = path.hasPrefix("/") || path.hasPrefix("~/") || path.contains("/") || line != nil
        // `10:30`, `1:2:3` are times and ratios, not files.
        guard looksLikePath, path.contains(where: { $0.isLetter || $0 == "/" || $0 == "." || $0 == "_" }) else {
            return nil
        }
        return (lo..<hi, String(path), line, column)
    }

    /// An absolute, standardised path: `~/` expanded, relative paths made absolute against
    /// `cwd` (nil if there's none).
    public static func resolve(_ path: String, cwd: String?, home: String) -> String? {
        let absolute: String
        if path == "~" { absolute = home }
        else if path.hasPrefix("~/") { absolute = home + path.dropFirst(1) }
        else if path.hasPrefix("/") { absolute = path }
        else if let cwd { absolute = cwd + "/" + path }
        else { return nil }
        return (absolute as NSString).standardizingPath
    }

    /// Programs whose output comes from somewhere with its own working directory: a
    /// multiplexer (its panes have their own, and Lite only sees the client's) or a remote
    /// session (paths are on another machine). With one in front, relative paths could only
    /// resolve against the wrong directory, so they aren't links; absolute and `~/` ones still are.
    static let elsewherePrograms: Set<String> = [
        "tmux", "screen", "zellij", "abduco", "dtach",
        "ssh", "autossh", "mosh", "mosh-client", "et", "telnet",
    ]

    /// Whether relative paths should resolve against the foreground process's directory
    /// while `program` (`TerminalSession.runningProgram`; nil = the shell) is in front.
    public static func resolvesRelativePaths(whileRunning program: String?) -> Bool {
        guard let program else { return true }
        return !elsewherePrograms.contains(program.lowercased())
    }
}

/// The shell command that opens a file in `$EDITOR`, for a login shell (see
/// `AppDelegate.openInEditor`). `$EDITOR` is unquoted so `code --wait` works.
///
/// Editors disagree on line numbers: vi, vim, nvim, nano, emacs and kakoune take
/// `+line file`; VS Code wants `-g file:line:col`; Helix, micro, Zed and Sublime take
/// `file:line:col`. `vi file:12` would open a new file called "file:12".
public enum EditorCommand {
    public static func shell(path: String, line: Int? = nil, column: Int? = nil) -> String {
        guard let line else { return "exec ${EDITOR:-vi} \(quoted(path))" }
        let colon = quoted(path + ":\(line)" + (column.map { ":\($0)" } ?? ""))
        let plus = "+\(line) \(quoted(path))"
        // `${e%% *}` is the command without its arguments; `${…##*/}` its name without the directory.
        return """
            e=${EDITOR:-vi}; n=${e%% *}; case ${n##*/} in \
            vi|vim|nvim|nano|emacs|emacsclient|kak|mg) exec $e \(plus);; \
            code|code-insiders|cursor|codium) exec $e -g \(colon);; \
            *) exec $e \(colon);; esac
            """
    }

    /// 'single-quoted' for POSIX shells (bash, zsh, sh).
    public static func quoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
