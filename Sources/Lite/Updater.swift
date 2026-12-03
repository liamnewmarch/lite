import AppKit
import TermCore

/// Updates from GitHub releases, driven by one item in the Lite menu that changes with the state:
///
///   Check for Updates…  →  Checking for Updates… (disabled)
///   Download Update…    →  Downloading Update… (disabled)
///   Restart to Update   →  quits (with the usual busy-tab confirmation) and reopens Lite
///
/// Lite checks once at launch and when the item is clicked, at most once a minute (silently;
/// a manual check inside the minute says it's up to date). Nothing downloads until the user asks.
/// Downloads must carry a valid Ed25519 signature (`UpdateSignature`); the new app is swapped
/// in place, so "Later" just means the next launch runs it.
///
/// Testing: `LITE_UPDATE_FEED` points at another latest-release JSON (any URL, including
/// file://), `LITE_UPDATE_PUBLIC_KEY` (only with it) replaces the signing key, and the location
/// rule (only /Applications or ~/Applications) is lifted.
@MainActor
final class Updater: NSObject, NSMenuItemValidation {
    enum State {
        case idle
        case checking
        case available(UpdateRelease)
        case downloading(UpdateRelease)
        case installed(AppVersion)
    }

    private(set) var state: State = .idle { didSet { updateMenuItem() } }
    /// Lite › Check for Updates… (MainMenu.updatesID).
    weak var menuItem: NSMenuItem? {
        didSet {
            menuItem?.target = self
            menuItem?.action = #selector(menuAction(_:))
            updateMenuItem()
        }
    }
    private var relaunchOnQuit = false

    private let current = AppVersion(LiteInfo.version)!
    private let testFeed = ProcessInfo.processInfo.environment["LITE_UPDATE_FEED"].flatMap(URL.init(string:))
    private var feedURL: URL {
        testFeed ?? URL(string: "https://api.github.com/repos/liamnewmarch/lite/releases/latest")!
    }
    private var publicKey: String {
        testFeed == nil ? UpdateSignature.publicKey
            : ProcessInfo.processInfo.environment["LITE_UPDATE_PUBLIC_KEY"] ?? UpdateSignature.publicKey
    }
    /// When the last check started (user defaults, so it holds across relaunches). Test feeds
    /// keep their own, so testing doesn't hold up the real app's checks.
    private var lastCheckKey: String { testFeed == nil ? "UpdateLastCheck" : "UpdateLastCheck.test" }

    enum UpdateError: Error {
        case http(Int), badSignature, unexpectedBundle(String), toolFailed(String, Int32)
    }

    // MARK: - Menu

    @objc func menuAction(_ sender: Any?) {
        switch state {
        case .idle: check(manual: true)
        case .available(let release): download(release)
        case .installed: restart()
        case .checking, .downloading: break
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch state {
        case .checking, .downloading: false
        default: true
        }
    }

    private func updateMenuItem() {
        menuItem?.title = switch state {
        case .idle: "Check for Updates…"
        case .checking: "Checking for Updates…"
        case .available: "Download Update…"
        case .downloading: "Downloading Update…"
        case .installed: "Restart to Update"
        }
    }

    // MARK: - Checking

    func checkAtLaunch() { check(manual: false) }

    private func check(manual: Bool) {
        guard case .idle = state else { return }
        let defaults = UserDefaults.standard
        let now = Date()
        guard UpdateCheckThrottle(lastCheck: defaults.object(forKey: lastCheckKey) as? Date).allows(at: now) else {
            if manual { showUpToDate() }
            return
        }
        defaults.set(now, forKey: lastCheckKey)
        state = .checking
        Task {
            do {
                let (data, _) = try await fetch(feedURL)
                let release = try UpdateRelease.parse(data)
                if release.version > current {
                    print("[update] \(release.version) is available (running \(current))")
                    state = .available(release)
                } else {
                    state = .idle
                    if manual { showUpToDate() }
                }
            } catch {
                print("[update] check failed: \(error)")
                state = .idle
                if manual { showError() }
            }
        }
    }

    /// GET, failing on anything but 200 (GitHub's rate limit is a 403 or 429).
    private func fetch(_ url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Lite/\(LiteInfo.version)", forHTTPHeaderField: "User-Agent") // GitHub requires one
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw UpdateError.http(http.statusCode) }
        return (data, response)
    }

    // MARK: - Downloading and installing

    private func download(_ release: UpdateRelease) {
        guard let archiveURL = release.archiveURL, let signatureURL = release.signatureURL, canUpdateInPlace else {
            // No signed archive (a release from before the updater), or Lite isn't somewhere
            // it can replace itself: the release page has the download.
            print("[update] can't update in place; opening \(release.pageURL)")
            NSWorkspace.shared.open(release.pageURL)
            return
        }
        state = .downloading(release)
        Task {
            do {
                try await install(release, archive: archiveURL, signature: signatureURL)
                print("[update] installed \(release.version)")
                state = .installed(release.version)
            } catch {
                print("[update] download failed: \(error)")
                state = .available(release)
                showError()
            }
        }
    }

    /// Only a copy in /Applications or ~/Applications that we may replace. Not a dev build in
    /// build/, and not one macOS is running from a randomised read-only path (App Translocation:
    /// a downloaded app that was opened without being moved).
    private var canUpdateInPlace: Bool {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let parent = app.deletingLastPathComponent().path
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parent), fm.isWritableFile(atPath: app.path),
              !app.path.contains("/AppTranslocation/") else { return false }
        if testFeed != nil { return true }
        return parent == "/Applications" || parent == fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
    }

    private func install(_ release: UpdateRelease, archive archiveURL: URL, signature signatureURL: URL) async throws {
        let fm = FileManager.default
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        // A temporary folder on the app's own volume, so the final swap is a rename.
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: work) }

        let (archive, _) = try await fetch(archiveURL)
        let (signature, _) = try await fetch(signatureURL)
        guard UpdateSignature.isValid(signature: signature, for: archive, publicKey: publicKey) else {
            throw UpdateError.badSignature
        }
        let tgz = work.appendingPathComponent(UpdateRelease.archiveName(for: release.version))
        try archive.write(to: tgz)
        let extracted = work.appendingPathComponent("extracted")
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false)
        try await Self.run("/usr/bin/tar", ["-xzf", tgz.path, "-C", extracted.path])

        // The signature covers the archive, but check what came out of it too.
        let newApp = extracted.appendingPathComponent("Lite.app")
        let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist"))
        let bundleID = info?["CFBundleIdentifier"] as? String
        let version = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init)
        guard bundleID == Bundle.main.bundleIdentifier else { throw UpdateError.unexpectedBundle("bundle id \(bundleID ?? "none")") }
        guard version == release.version else { throw UpdateError.unexpectedBundle("version \(version?.description ?? "none")") }
        try await Self.run("/usr/bin/codesign", ["--verify", "--strict", newApp.path])

        // Swap atomically. The running copy keeps working: its code is already loaded, and the
        // shaders were compiled at launch.
        _ = try fm.replaceItemAt(app, withItemAt: newApp)
    }

    private static func run(_ tool: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        if status != 0 { throw UpdateError.toolFailed(tool, status) }
    }

    // MARK: - Restarting

    /// Quits through the usual path (so busy tabs still ask); `terminate` only returns when the
    /// quit was cancelled, and then there's nothing to relaunch.
    private func restart() {
        relaunchOnQuit = true
        NSApp.terminate(nil)
        relaunchOnQuit = false
    }

    /// From `applicationWillTerminate`: a small shell waits for this process to exit, then
    /// opens the (new) app. If it can't be started, Lite just quits.
    func applicationWillTerminate() {
        guard relaunchOnQuit else { return }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", #"while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open "$2""#,
                            "lite-relaunch", String(getpid()), Bundle.main.bundleURL.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do { try helper.run() } catch { print("[update] couldn't relaunch: \(error)") }
    }

    // MARK: - Alerts (manual checks only)

    private func showUpToDate() {
        let alert = NSAlert()
        alert.messageText = "Lite is up-to-date."
        alert.informativeText = "Version \(LiteInfo.version)"
        alert.runModal()
    }

    private func showError() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "An error occurred."
        alert.informativeText = "Try again later."
        alert.runModal()
    }
}
