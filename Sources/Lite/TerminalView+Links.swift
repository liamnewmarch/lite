import AppKit
import TermCore

/// Links: holding Cmd underlines the URL, OSC 8 hyperlink or file path under the mouse
/// (and shows a pointing hand); Cmd-click opens it. URLs of any scheme go to macOS; file
/// paths open in `$EDITOR` in a new tab (directories in Finder).
///
/// Finding links: `TerminalEngine.linkCandidate` (under the engine's lock) returns the
/// hyperlink or the logical line under the mouse; `LinkCandidate.link` (TermCore, pure)
/// finds the URL or path in it and checks the file exists.
extension TerminalView {
    /// Cmd, without Control or Option (Shift is fine).
    static func wantsLinks(_ flags: NSEvent.ModifierFlags) -> Bool {
        let f = flags.intersection(.deviceIndependentFlagsMask)
        return f.contains(.command) && !f.contains(.control) && !f.contains(.option)
    }

    /// The link at a point in window coordinates, if any.
    func link(at windowPoint: NSPoint) -> TerminalLink? {
        guard let session, let c = cellIfInGrid(at: convert(windowPoint, from: nil)) else { return nil }
        let point = GridPoint(row: session.engine.viewport.topRow + c.row, col: c.col)
        guard let candidate = session.engine.linkCandidate(at: point) else { return nil }
        // The tab's directory (its foreground process's) only when a relative path needs it,
        // and not when tmux, ssh… is in front: their text comes from another directory.
        return candidate.link(cwd: {
                                  LinkDetector.resolvesRelativePaths(whileRunning: session.runningProgram)
                                      ? session.currentDirectory : nil
                              },
                              fileExists: { FileManager.default.fileExists(atPath: $0) })
    }

    /// Re-checks the link under the mouse: after Cmd is pressed or released, the mouse
    /// moves, or the text under it changes.
    func updateHoveredLink(flags: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        var link: TerminalLink?
        if let window, window.isKeyWindow, Self.wantsLinks(flags) {
            link = self.link(at: window.mouseLocationOutsideOfEventStream)
        }
        guard link != hoveredLink else { return }
        hoveredLink = link
        (link == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
        setNeedsRender()
    }

    /// Underlines the link's visible cells on this frame's copy of the grid.
    func underline(_ link: TerminalLink, in frame: inout GridSnapshot) {
        guard let top = session?.engine.viewport.topRow, frame.cols > 0 else { return }
        let first = max(link.start.row, top), last = min(link.end.row, top + frame.rows - 1)
        guard first <= last else { return }
        for row in first...last {
            let lo = row == link.start.row ? link.start.col : 0
            let hi = row == link.end.row ? link.end.col : frame.cols - 1
            guard lo <= hi else { continue }
            for col in lo...min(hi, frame.cols - 1) {
                let i = (row - top) * frame.cols + col
                frame.cells[i].attrs.insert(.underline)
                frame.cells[i].underlineStyle = .single // over a program's curly one, say
                frame.cells[i].underlineColor = .default
            }
        }
    }

    func open(_ link: TerminalLink) {
        switch link.target {
        case .url(let string):
            guard let url = Self.openableURL(string) else { NSSound.beep(); return }
            print("[link] open url \(url.scheme ?? "?")")
            if !NSWorkspace.shared.open(url) { NSSound.beep() }
        case .file(let path, let line, let column):
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { NSSound.beep(); return }
            print("[link] open \(isDirectory.boolValue ? "directory" : "file")")
            if isDirectory.boolValue {
                NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
            } else {
                (NSApp.delegate as? AppDelegate)?.openInEditor(path: path, line: line, column: column)
            }
        }
    }

    /// A URL macOS can open. `file://` links name a host (`ls --hyperlink` writes
    /// `file://<hostname>/path`), which `NSWorkspace` won't open: drop it when it's this Mac,
    /// and refuse other hosts' files.
    static func openableURL(_ string: String) -> URL? {
        guard let url = URL(string: string), url.scheme != nil else { return nil }
        guard url.isFileURL, let host = url.host(), !host.isEmpty, host != "localhost" else { return url }
        guard isThisMac(host) else { return nil }
        return URL(fileURLWithPath: url.path(percentEncoded: false))
    }

    private static func isThisMac(_ host: String) -> Bool {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return false }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
        let short = { (s: String) in s.split(separator: ".").first.map(String.init) ?? s }
        let h = host.lowercased()
        return h == name || short(h) == short(name)
    }
}
