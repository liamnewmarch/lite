import Foundation

/// The control interface: a Unix socket the app listens on (when `control-socket = true`)
/// and the `lite` command-line tool talks to. One JSON request per connection, one
/// line each way.
///
/// It exists so scripts and agents can drive the real app: open tabs, type, read the
/// screen, take screenshots. Sending keys to a shell runs commands, so it's off by
/// default, and the socket is only accessible to the user (mode 0600, in the per-user
/// temporary directory).
public enum Control {
    /// `$DARWIN_USER_TEMP_DIR/lite-control.sock`: the same for the app (launched by
    /// launchd) and for shells, unlike `$TMPDIR`, which a shell may change.
    /// `LITE_CONTROL_SOCKET` overrides it (in both the app and `lite`).
    public static var socketPath: String {
        if let override = overridePath { return override }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let dir = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0
            ? String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            : NSTemporaryDirectory()
        return (dir as NSString).appendingPathComponent("lite-control.sock")
    }

    /// `LITE_CONTROL_SOCKET`, if set: a separate socket, e.g. to drive a development build
    /// next to the installed app. Setting it also turns the socket on in that app.
    public static var overridePath: String? {
        ProcessInfo.processInfo.environment["LITE_CONTROL_SOCKET"].flatMap { $0.isEmpty ? nil : $0 }
    }

    public struct Request: Codable, Sendable, Equatable {
        public var command: String
        /// The tab to act on (`-t`); nil = the focused tab, where allowed.
        public var tab: Int?
        public var text: String?
        public var keys: [String]?
        /// `new-tab`/`new-window`: a shell command run by the login shell (`-l -c`).
        public var run: String?
        public var cwd: String?
        public var path: String?
        /// `new-tab`/`new-window`: a `[[profiles]]` name (nil = the default profile).
        public var profile: String?
        /// Settings from the command line (`--font-size 15`), as typed: `new-tab`,
        /// `new-window`, `set-option`. `get-option` uses `keys` for the names to read.
        public var options: [String: String]?

        public init(command: String, tab: Int? = nil, text: String? = nil, keys: [String]? = nil,
                    run: String? = nil, cwd: String? = nil, path: String? = nil, profile: String? = nil,
                    options: [String: String]? = nil) {
            self.profile = profile
            self.options = options
            self.command = command
            self.tab = tab
            self.text = text
            self.keys = keys
            self.run = run
            self.cwd = cwd
            self.path = path
        }
    }

    public struct Response: Codable, Sendable, Equatable {
        public var ok: Bool
        public var error: String?
        public var tabs: [TabInfo]?
        public var tab: TabInfo?
        public var screen: Screen?
        /// `get-option`: each setting's value, written as TOML.
        public var options: [Option]?

        public init(ok: Bool = true, error: String? = nil, tabs: [TabInfo]? = nil, tab: TabInfo? = nil,
                    screen: Screen? = nil, options: [Option]? = nil) {
            self.options = options
            self.ok = ok
            self.error = error
            self.tabs = tabs
            self.tab = tab
            self.screen = screen
        }

        public static func failure(_ message: String) -> Response { Response(ok: false, error: message) }
    }

    public struct Option: Codable, Sendable, Equatable {
        public var key: String
        /// As TOML (`15`, `'#101010'`, `true`); nil when unset (the default applies).
        public var value: String?
        /// "command line" for a tab's own override, else "config".
        public var source: String
        public init(key: String, value: String?, source: String) {
            self.key = key
            self.value = value
            self.source = source
        }
    }

    public struct TabInfo: Codable, Sendable, Equatable {
        public var id: Int
        /// The id of the first tab in this tab's window: tabs with the same `window` share one.
        public var window: Int
        public var title: String
        public var cols: Int
        public var rows: Int
        public var pid: Int32?
        public var cwd: String?
        /// The foreground program when it isn't the tab's own process (vim, ssh…).
        public var program: String?
        public var focused: Bool
        /// The tab's profile name.
        public var profile: String?
        /// Its command-line settings (`--font-size 15`), written as TOML.
        public var options: [String: String]?

        public init(id: Int, window: Int, title: String, cols: Int, rows: Int, pid: Int32?, cwd: String?,
                    program: String?, focused: Bool, profile: String? = nil, options: [String: String]? = nil) {
            self.profile = profile
            self.options = options
            self.id = id
            self.window = window
            self.title = title
            self.cols = cols
            self.rows = rows
            self.pid = pid
            self.cwd = cwd
            self.program = program
            self.focused = focused
        }
    }

    public struct Screen: Codable, Sendable, Equatable {
        /// The visible rows (scrolled-back view included), trailing blanks trimmed.
        public var lines: [String]
        public var cursor: Cursor
        public var cols: Int
        public var rows: Int
        public var title: String
        public var alternateScreen: Bool
        /// Kitty keyboard protocol flags the program enabled (0 = legacy keys).
        public var kittyKeyboardFlags: Int
        /// Rows scrolled back from the live screen (0 = live).
        public var scrollOffset: Int
        /// xterm modifyOtherKeys mode the program set (0 = off; tmux sets 2 with `extkeys`).
        public var modifyOtherKeys: Int?

        public struct Cursor: Codable, Sendable, Equatable {
            public var row: Int
            public var col: Int
            public var visible: Bool
            public init(row: Int, col: Int, visible: Bool) {
                self.row = row
                self.col = col
                self.visible = visible
            }
        }

        public init(lines: [String], cursor: Cursor, cols: Int, rows: Int, title: String, alternateScreen: Bool,
                    kittyKeyboardFlags: Int, scrollOffset: Int, modifyOtherKeys: Int? = nil) {
            self.modifyOtherKeys = modifyOtherKeys
            self.lines = lines
            self.cursor = cursor
            self.cols = cols
            self.rows = rows
            self.title = title
            self.alternateScreen = alternateScreen
            self.kittyKeyboardFlags = kittyKeyboardFlags
            self.scrollOffset = scrollOffset
        }
    }

    public enum SocketError: Error, CustomStringConvertible {
        case system(String, Int32)
        case pathTooLong(String)
        case inUse
        case badReply

        public var description: String {
            switch self {
            case .system(let what, let code): "\(what): \(String(cString: strerror(code)))"
            case .pathTooLong(let path): "socket path too long (Unix sockets allow 103 bytes): \(path)"
            case .inUse: "another Lite is already listening there"
            case .badReply: "unreadable reply from Lite"
            }
        }
    }

    // MARK: - Client

    /// Sends one request and waits for the reply (up to `timeout` seconds).
    public static func send(_ request: Request, path: String = socketPath, timeout: TimeInterval = 30) throws -> Response {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.system("socket", errno) }
        defer { close(fd) }
        try withAddress(path) { addr, len in
            guard connect(fd, addr, len) == 0 else { throw SocketError.system("connect", errno) }
        }
        setTimeout(fd, timeout)
        try writeLine(fd, JSONEncoder().encode(request))
        guard let line = readLine(fd) else { throw SocketError.badReply }
        do { return try JSONDecoder().decode(Response.self, from: line) } catch { throw SocketError.badReply }
    }

    // MARK: - Server

    /// Listens on `path` (replacing a stale socket file), mode 0600. Each connection is
    /// handled on a background queue; `handler` produces the reply.
    ///
    /// Two Lites can be configured with the same path (a development build reading your usual
    /// config): the second refuses (`inUse`) instead of taking over the first one's socket, and
    /// `stop()` only removes the file if it's still this server's.
    public final class Server: @unchecked Sendable {
        private let source: DispatchSourceRead
        public let path: String
        /// The socket file's inode once bound, so `stop()` leaves a newer server's file alone.
        private var inode: ino_t = 0

        public init(path: String = Control.socketPath, handler: @escaping @Sendable (Request) -> Response) throws {
            self.path = path
            if Control.isListening(path) { throw SocketError.inUse }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw SocketError.system("socket", errno) }
            unlink(path) // a stale file from a Lite that didn't quit cleanly
            // A client that hangs up before the reply (a timed-out `lite`, `isListening`) mustn't
            // SIGPIPE the process. Set on the listener: accepted sockets inherit it, and setting it
            // on one whose peer has already gone fails (EINVAL).
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            do {
                try withAddress(path) { addr, len in
                    // umask so the socket is created 0600, with no window where it's wider.
                    let old = umask(0o177)
                    defer { umask(old) }
                    guard bind(fd, addr, len) == 0 else { throw SocketError.system("bind", errno) }
                }
                guard listen(fd, 8) == 0 else { throw SocketError.system("listen", errno) }
                inode = Control.inode(path) ?? 0
            } catch {
                close(fd)
                throw error
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

            let queue = DispatchQueue(label: "lite.control")
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler {
                while true {
                    let client = accept(fd, nil, nil)
                    guard client >= 0 else { return } // EAGAIN: no more pending
                    DispatchQueue.global().async {
                        defer { close(client) }
                        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                        Control.setTimeout(client, 30)
                        let response: Response
                        if let line = Control.readLine(client), let request = try? JSONDecoder().decode(Request.self, from: line) {
                            response = handler(request)
                        } else {
                            response = .failure("malformed request")
                        }
                        if let data = try? JSONEncoder().encode(response) { try? Control.writeLine(client, data) }
                    }
                }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
        }

        /// Stops listening and removes the socket file, unless another server has replaced it.
        public func stop() {
            source.cancel()
            if inode != 0, Control.inode(path) == inode { unlink(path) }
        }

        deinit { source.cancel() }
    }

    // MARK: - Plumbing

    /// Whether something accepts connections on `path`.
    static func isListening(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return (try? withAddress(path) { addr, len in
            guard connect(fd, addr, len) == 0 else { throw SocketError.system("connect", errno) }
        }) != nil
    }

    private static func inode(_ path: String) -> ino_t? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_ino : nil
    }

    private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw SocketError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        try withUnsafePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    fileprivate static func setTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - seconds.rounded(.down)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    fileprivate static func writeLine(_ fd: Int32, _ data: Data) throws {
        var bytes = [UInt8](data)
        bytes.append(0x0A)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; throw SocketError.system("write", errno) }
            offset += n
        }
    }

    /// Reads up to the first newline (or EOF); nil on error, timeout or nothing read.
    fileprivate static func readLine(_ fd: Int32, limit: Int = 64 << 20) -> Data? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while data.count < limit {
            let n = read(fd, &buf, buf.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            if let nl = buf[..<n].firstIndex(of: 0x0A) {
                data.append(contentsOf: buf[..<nl])
                return data
            }
            data.append(contentsOf: buf[..<n])
        }
        return data.isEmpty ? nil : data
    }
}
