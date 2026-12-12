import AppKit
import TermCore
import TOML
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Window controllers are owned here; AppKit only holds windows weakly via the controller.
    private(set) var controllers: [TerminalWindowController] = []
    private var nextTabID = 1
    private var controlServer: Control.Server?
    /// The default profile (the config's top level): app-wide settings live here.
    private(set) var config = Config()
    /// All profiles, for tabs and the profile menus.
    private(set) var configFile = ConfigFile()
    private var configWatcher: ConfigWatcher?
    private let updater = Updater()

    /// `Lite -e "command"`: run a command in the first window instead of a shell
    /// (like `xterm -e`); the app quits when that window closes.
    private let startupCommand: String? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-e"), i + 1 < args.count else { return nil }
        return args[(i + 1)...].joined(separator: " ")
    }()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launching finishes, so a notification click that launched Lite is delivered.
        Notifier.shared.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()
        // View › Show/Hide Tab Bar (and the tab bar's own menu) changes how much of each tab's
        // window the bar covers without a layout pass: re-measure that window's tabs.
        NotificationCenter.default.addObserver(forName: NSMenu.didSendActionNotification, object: nil,
                                               queue: .main) { note in
            let item = note.userInfo?["MenuItem"] as? NSMenuItem
            guard item?.action == #selector(NSWindow.toggleTabBar(_:)) else { return }
            MainActor.assumeIsolated {
                for case let c as TerminalWindowController in NSApp.windows.map(\.windowController) {
                    c.remeasureTabGroup()
                }
            }
        }
        loadConfig(showErrors: true)
        configWatcher = ConfigWatcher(url: Config.fileURL) { [weak self] in self?.loadConfig(showErrors: true) }
        newWindow(command: startupCommand)
        NSApp.activate()
        updater.menuItem = NSApp.mainMenu?.items.lazy.compactMap(\.submenu).compactMap {
            $0.items.first { $0.identifier == MainMenu.updatesID }
        }.first
        if startupCommand == nil { // not for `-e` runs
            updater.checkAtLaunch()
            Notifier.shared.requestPermission()
        }
    }

    /// Standard Mac behaviour: closing the last window keeps the app running (unless
    /// `quit-after-last-window-closed = true`); clicking the Dock icon opens a fresh window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        config.quitAfterLastWindowClosed || startupCommand != nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { newWindow(nil) }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Confirm before quitting if any tab is running something other than its shell.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let busy = controllers.compactMap(\.runningProgram)
        guard !busy.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Lite?"
        let names = Set(busy).sorted().joined(separator: ", ")
        alert.informativeText = busy.count == 1
            ? "\(names) is still running in a tab. Quitting will end it."
            : "\(busy.count) tabs are running programs (\(names)). Quitting will end them."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // MARK: - Windows

    /// A window/tab controller for `profile` (a `[[profiles]]` name; nil = default).
    func makeController(frame: NSRect? = nil, profile: String? = nil,
                        overrides: [String: TOMLValue] = [:]) -> TerminalWindowController {
        let settings = configFile.profile(named: profile)
        let controller = TerminalWindowController(config: settings, overrides: overrides, frame: frame, tabID: nextTabID)
        controller.profileName = profile == nil || settings.profileName != profile ? nil : profile
        nextTabID += 1
        controller.onClose = { [weak self, weak controller] in
            self?.controllers.removeAll { $0 === controller }
        }
        controllers.append(controller)
        return controller
    }

    /// The key window's controller, e.g. to inherit its working directory.
    var keyController: TerminalWindowController? {
        controllers.first { $0.window?.isKeyWindow == true }
    }

    /// Cmd-N. Respects the system "Prefer tabs" setting via `tabbingMode = .automatic`.
    @objc func newWindow(_ sender: Any?) { newWindow(command: nil) }

    @discardableResult
    func newWindow(command: String?, title: String? = nil, directory: String? = nil,
                   profile: String? = nil, overrides: [String: TOMLValue] = [:]) -> TerminalWindowController {
        let settings = ConfigOverrides.applied(overrides, to: configFile.profile(named: profile))
        let directory = directory ?? inheritedDirectory(for: settings)
        let controller = makeController(profile: profile, overrides: overrides)
        if settings.windowMaximize, let window = controller.window,
           let screen = NSApp.keyWindow?.screen ?? NSScreen.main {
            // Like zooming (double-clicking the title bar): fill the screen, minus the
            // menu bar and Dock. Not full screen mode.
            window.setFrame(screen.visibleFrame, display: false)
        } else if let key = NSApp.keyWindow {
            controller.window?.cascadeTopLeft(from: key.frame.origin)
        }
        controller.showWindow(nil)
        controller.start(directory: directory, command: command, title: title)
        return controller
    }

    /// Where a new tab/window with these settings starts: the focused tab's directory with
    /// `inherit-working-directory`, else nil (home).
    func inheritedDirectory(for settings: Config) -> String? {
        settings.inheritWorkingDirectory ? keyController?.currentDirectory : nil
    }

    /// Shell > New Window with Profile > (name in `representedObject`).
    @objc func newWindowWithProfile(_ sender: NSMenuItem) {
        newWindow(command: nil, profile: sender.representedObject as? String)
    }

    /// Shell > New Tab with Profile > : a tab in the key window, or a new window.
    @objc func newTabWithProfile(_ sender: NSMenuItem) {
        newTab(profile: sender.representedObject as? String)
    }

    /// A tab with `profile` (nil = default) in the key window, or a new window.
    func newTab(profile: String?) {
        if let key = keyController {
            key.addTab(directory: inheritedDirectory(for: configFile.profile(named: profile)), profile: profile)
        } else {
            newWindow(command: nil, profile: profile)
        }
    }

    /// Shows the profile menu group only when there are `[[profiles]]`, listing the
    /// default profile first. `representedObject` is nil for the default.
    private func updateProfileMenus() {
        guard let shell = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "Shell" })?.submenu else { return }
        let hidden = configFile.profiles.isEmpty
        for item in shell.items where item.identifier?.rawValue.hasPrefix(MainMenu.profileItemPrefix) == true {
            item.isHidden = hidden
            guard let submenu = item.submenu else { continue }
            let action = item.identifier == MainMenu.newTabWithProfileID
                ? #selector(newTabWithProfile(_:)) : #selector(newWindowWithProfile(_:))
            submenu.removeAllItems()
            for (i, profile) in configFile.allProfiles.enumerated() {
                let entry = NSMenuItem(title: profile.profileName, action: action, keyEquivalent: "")
                entry.target = self
                entry.representedObject = i == 0 ? nil : profile.profileName
                if i > 0 { // the default's entry is New Tab / New Window's twin
                    let name = profile.profileName
                    entry.identifier = MainMenu.commandID(item.identifier == MainMenu.newTabWithProfileID
                                                          ? .newTab(profile: name) : .newWindow(profile: name))
                }
                submenu.addItem(entry)
                if i == 0 && configFile.profiles.count > 0 { submenu.addItem(.separator()) }
            }
        }
    }

    /// Cmd-T when no window is key (e.g. all windows closed). When a window is key,
    /// `TerminalWindowController.newWindowForTab` handles it first via the responder chain.
    @objc func newWindowForTab(_ sender: Any?) {
        newWindow(sender)
    }

    // MARK: - Control interface

    /// Starts or stops the control socket to match `control-socket`.
    private func updateControlServer() {
        let wanted = config.controlSocket || Control.overridePath != nil
        if wanted, controlServer == nil {
            do {
                controlServer = try Control.Server { request in ControlHandler.handleOnMain(request) }
                print("[control] listening on \(Control.socketPath)")
            } catch {
                print("[control] couldn't listen on \(Control.socketPath): \(error)")
            }
        } else if !wanted, let server = controlServer {
            server.stop()
            controlServer = nil
            print("[control] stopped")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controlServer?.stop()
        updater.applicationWillTerminate()
    }

    // MARK: - Config

    private func loadConfig(showErrors: Bool) {
        var (loaded, diagnostics) = ConfigFile.load()
        var checkedFonts: Set<String> = []
        for profile in loaded.allProfiles where checkedFonts.insert(profile.fontFamily ?? "").inserted {
            if let warning = profile.makeFont().1 {
                let who = profile.profileName == loaded.defaultProfile.profileName ? "" : "[[profiles]] \"\(profile.profileName)\": "
                diagnostics.append(.init(line: 0, message: who + warning))
            }
        }
        let changed = loaded != configFile
        configFile = loaded
        config = loaded.defaultProfile
        if changed { controllers.forEach { $0.apply(loaded.profile(named: $0.profileName)) } }
        updateControlServer()
        updateProfileMenus()
        MainMenu.applyBindings(config.keyBindings)
        for d in diagnostics { print("[config] \(Config.fileURL.path): \(d)") }
        if showErrors && !diagnostics.isEmpty { presentConfigErrors(diagnostics) }
    }

    private func presentConfigErrors(_ diagnostics: [Config.Diagnostic]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Problems in your Lite config"
        let lines = diagnostics.prefix(12).map { $0.line > 0 ? "Line \($0.line): \($0.message)" : $0.message }
        alert.informativeText = lines.joined(separator: "\n")
            + (diagnostics.count > 12 ? "\n…and \(diagnostics.count - 12) more" : "")
            + "\n\nEverything else was applied."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open Config")
        if alert.runModal() == .alertSecondButtonReturn { openSettings(nil) }
    }

    /// Lite › About Lite: the standard panel (name, icon, version from Info.plist) with a
    /// link to the project in the credits area.
    @objc func showAbout(_ sender: Any?) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let credits = NSAttributedString(string: LiteInfo.homepage, attributes: [
            .link: URL(string: LiteInfo.homepage)!,
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .paragraphStyle: paragraph,
        ])
        // `.version` is the build number, shown in brackets after the version; it's the same
        // string here, so leave it empty to show just "Version 2026.12.2".
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .version: ""])
        NSApp.activate()
    }

    /// Lite > Settings… (Cmd-,): creates the config file (schema + docs link) if
    /// needed and opens it in `$EDITOR`, in a new tab of the current window.
    ///
    /// The editor runs through the login shell: an app started from the Dock doesn't
    /// inherit `$EDITOR` from shell profiles, but a login shell reads them. `$EDITOR`
    /// is left unquoted so values with arguments (`code --wait`) work; vi if unset.
    /// Saving reloads the config as usual; quitting the editor closes the tab.
    @objc func openSettings(_ sender: Any?) {
        guard let url = ensureConfigFile() else { NSSound.beep(); return }
        openInEditor(path: url.path, title: "Settings")
    }

    /// Opens a file in `$EDITOR` (at a line, if given) in a new tab of the key window, or a
    /// new window. Settings… and Cmd-clicked file paths. Runs through the login shell, which
    /// reads `$EDITOR` from the shell profile (a Dock-launched app doesn't inherit it).
    func openInEditor(path: String, line: Int? = nil, column: Int? = nil, title: String? = nil) {
        let command = EditorCommand.shell(path: path, line: line, column: column)
        let directory = (path as NSString).deletingLastPathComponent
        let title = title ?? (path as NSString).lastPathComponent
        if let key = keyController {
            key.addTab(directory: directory, command: command, title: title)
        } else {
            newWindow(command: command, title: title, directory: directory)
        }
    }

    /// Lite > Open Settings in Default App (Option-Cmd-,, shown while holding Option).
    @objc func openSettingsInDefaultApp(_ sender: Any?) {
        guard let url = ensureConfigFile() else { NSSound.beep(); return }
        if let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// The config file, created from `Config.template` if missing.
    private func ensureConfigFile() -> URL? {
        let url = Config.fileURL
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return url }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The schema ships in the bundle (Contents/Resources/config.schema.json, made by `make`).
            let schema = Bundle.main.url(forResource: "config.schema", withExtension: "json")?.path
                ?? ConfigSchema.defaultPath
            try Config.template(schemaPath: schema).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            print("[config] couldn't create \(url.path): \(error)")
            return nil
        }
        configWatcher?.restart() // the directory may not have existed before
        return url
    }

    @objc func reloadConfig(_ sender: Any?) {
        loadConfig(showErrors: true)
    }
}

extension Config {
    /// The configured font, or the system monospaced font (with a warning if the
    /// family wasn't found or isn't monospaced).
    @MainActor
    func makeFont() -> (CTFont, warning: String?) {
        let size = CGFloat(fontSize)
        let fallback = NSFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        guard let family = fontFamily else { return (fallback, nil) }
        guard let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
                ?? NSFont(name: family, size: size) else {
            return (fallback, "font-family \"\(family)\" isn't installed; using the system font")
        }
        let warning = Self.isMonospaced(font as CTFont) ? nil : "font-family \"\(family)\" isn't monospaced; text may overlap"
        return (font as CTFont, warning)
    }

    /// Whether the font's text characters share one advance width. `NSFont.isFixedPitch`
    /// isn't reliable: Nerd Font variants clear it because of their wide icon glyphs,
    /// even though letters, digits and punctuation are all the same width.
    static func isMonospaced(_ font: CTFont) -> Bool {
        var chars = Array("iMW.0_".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        guard CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count) else { return false }
        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyphs, &advances, glyphs.count)
        let widths = advances.map(\.width)
        guard let first = widths.first, first > 0 else { return false }
        return widths.allSatisfy { abs($0 - first) < 0.01 }
    }
}

/// Watches the config file (and its directory, since editors often save by
/// writing a new file and renaming it over the old one) and calls `onChange`,
/// debounced, after it's modified.
@MainActor
final class ConfigWatcher {
    private let url: URL
    private let onChange: () -> Void
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        restart()
    }

    func restart() {
        sources.forEach { $0.cancel() }
        sources = []
        for path in [url.deletingLastPathComponent().path, url.path] {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.changed() } }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    private func changed() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.restart() // the file may have been replaced: watch the new one
                self.onChange()
            }
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }
}
