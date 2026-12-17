import AppKit
import TermCore
import TOML
import TermRender

/// One window == one tab == one shell session.
///
/// Creation is two-step: `init` builds the window, then the caller places it
/// (cascade, or join a tab group) and calls `start()`. The shell is spawned only
/// once the window has its final frame and layout (including the tab bar), so it
/// starts at the right size instead of getting an immediate SIGWINCH.
@MainActor
final class TerminalWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    var onClose: (() -> Void)?
    /// Stable id for the control interface (`lite list`, `-t`), unique for this run.
    let tabID: Int
    /// The `[[profiles]]` entry this tab uses; nil = the default profile (top level).
    var profileName: String?

    let terminalView: TerminalView
    private(set) var session: TerminalSession?
    /// The tab's profile as configured (default profile + its `[[profiles]]` entry).
    private var profileConfig: Config
    /// Settings from the command line (`lite new-tab --font-size 15`, `set-option`), on top
    /// of the profile. Kept across config reloads.
    private(set) var overrides: [String: TOMLValue]
    /// What the tab uses: `profileConfig` with `overrides` applied.
    private(set) var config: Config
    private var closeConfirmed = false

    init(config profile: Config, overrides: [String: TOMLValue] = [:], frame: NSRect? = nil, tabID: Int = 0) {
        self.profileConfig = profile
        self.overrides = overrides
        let config = ConfigOverrides.applied(overrides, to: profile)
        self.config = config
        self.tabID = tabID
        let context: RenderContext
        do {
            context = try RenderContext.shared()
        } catch {
            fatalError("[metal] \(error)")
        }
        let renderer = TerminalRenderer(context: context, font: config.makeFont().0,
                                        scale: NSScreen.main?.backingScaleFactor ?? 2, palette: config.palette)
        terminalView = TerminalView(renderer: renderer)
        terminalView.optionAsMeta = config.optionAsMeta
        terminalView.padding = config.windowPaddingPoints.map { CGFloat($0) }
        terminalView.keyBindings = config.keyBindings

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Mostly hidden chrome: the content extends under a transparent title bar,
        // traffic lights stay. The title still shows in the tab bar and Window menu.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Lite"
        window.minSize = NSSize(width: 240, height: 120)
        window.isReleasedWhenClosed = false

        // Native tabbing. All Lite windows share an identifier so they can merge.
        window.tabbingIdentifier = "com.liamnewmarch.lite.terminal"
        window.tabbingMode = .automatic
        window.contentView = terminalView

        super.init(window: window)
        window.delegate = self
        if let frame {
            window.setFrame(frame, display: false) // a tab: same frame as its window
        } else {
            if let size = Self.contentSize(for: config, window: window, renderer: renderer) {
                window.setContentSize(size)
            }
            window.center()
        }

        terminalView.onGridResize = { [weak self] g in self?.gridDidResize(g) }
        applyBackground()
    }

    /// The window's background, opacity and blur. Solid: the window's background is the
    /// terminal's (it shows in gaps during live resize). See-through: the window is clear
    /// and not opaque, so only the Metal layer's own alpha decides what shows through.
    private func applyBackground() {
        guard let window else { return }
        let opacity = config.backgroundOpacity
        terminalView.setBackgroundOpacity(opacity, cells: config.backgroundOpacityCells)
        window.isOpaque = opacity >= 1
        window.backgroundColor = opacity >= 1 ? config.palette.background.nsColor : .clear
        // The window server clips an opaque window to its rounded shape, but not a
        // see-through one: the terminal's square corners showed outside the window's.
        // So round them ourselves, except in full screen (square).
        let fullScreen = window.styleMask.contains(.fullScreen)
        let corner = Self.cornerRadius(of: window)
        terminalView.setCornerRadius(opacity < 1 && !fullScreen ? corner : 0)
        WindowBlur.apply(radius: opacity < 1 && config.backgroundBlur ? config.backgroundBlurRadius : 0,
                         cornerRadius: fullScreen ? 0 : corner, to: window)
        window.invalidateShadow() // a see-through window's shadow follows its pixels
    }

    /// The window's corner radius. There's no public API, so it's read from AppKit's
    /// private `_cornerRadius` if it's there (16 on macOS 27 for this window style).
    private static func cornerRadius(of window: NSWindow) -> CGFloat {
        let key = "_cornerRadius"
        guard window.responds(to: Selector(key)), let r = window.value(forKey: key) as? CGFloat, r > 0 else { return 16 }
        return r
    }

    /// Content size that fits `window-width` × `window-height` cells exactly, inside the
    /// padding and below the title bar. nil if neither is set. A dimension that isn't
    /// set keeps the window's current size.
    private static func contentSize(for config: Config, window: NSWindow, renderer: TerminalRenderer) -> NSSize? {
        guard config.windowWidth != nil || config.windowHeight != nil else { return nil }
        let m = renderer.metrics
        let scale = renderer.scale
        let pad = config.windowPaddingPoints.map { CGFloat($0) }
        let d = TerminalView.defaultPadding
        // The content view extends under the transparent title bar (full-size content).
        let titleBar = window.frame.height - window.contentLayoutRect.height
        var size = window.contentRect(forFrameRect: window.frame).size
        // Half a point of slack absorbs pixel rounding; less than a cell, so it's centred away.
        if let cols = config.windowWidth {
            let horizontal = (pad ?? d.left) + (pad ?? d.right)
            size.width = (horizontal + CGFloat(cols * m.cellWidth) / scale + 0.5).rounded(.up)
        }
        if let rows = config.windowHeight {
            let vertical = titleBar + (pad ?? d.top) + (pad ?? d.bottom)
            size.height = (vertical + CGFloat(rows * m.cellHeight) / scale + 0.5).rounded(.up)
        }
        return size
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Spawns what this tab runs at the window's current grid size, in `directory` if
    /// given. Call after placing the window.
    ///
    /// - `command`: a shell command run by the login shell (`-c`), e.g. `Lite -e` or the
    ///   settings editor. Otherwise the config's `command` (run directly), or else the
    ///   login shell.
    /// - `title`: the window title until the program sets one.
    func start(directory: String? = nil, command: String? = nil, title: String? = nil) {
        guard session == nil, let window else { return }
        window.layoutIfNeeded()
        let g = terminalView.computeGeometry()
        var shell: ShellCommand = if command == nil, let argv = config.command {
            .program(argv, directory: directory)
        } else {
            .loginShell(directory: directory, command: command)
        }
        // `[env]` and `--env`, on top of the terminal environment (they can override it).
        shell.environment = ShellCommand.applying(config.env, to: shell.environment,
                                                  home: shell.environment["HOME"] ?? NSHomeDirectory())
        let shellName = title ?? command ?? (shell.path as NSString).lastPathComponent

        var handlers = TerminalSession.Handlers()
        handlers.needsDisplay = { [weak self] in self?.terminalView.setNeedsRender() }
        handlers.title = { [weak self] title in self?.window?.title = title.isEmpty ? shellName : title }
        // Bells and programs' notifications: beep, notify and/or bounce (`NotificationPolicy`).
        // The settings are read on each event, so reloads and `lite set-option` apply at once.
        handlers.bell = { [weak self] in
            guard let self else { return }
            Notifier.shared.handle(.bell, in: self)
        }
        handlers.notify = { [weak self] notification in
            guard let self else { return }
            Notifier.shared.handle(.program, notification, in: self)
        }
        // OSC 52. The setting is read on each request, so reloads and `lite set-option` apply at once.
        handlers.clipboardCopy = { [weak self] text in
            guard let self, config.clipboardAccess != .none else { print("[clipboard] copy refused"); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            print("[clipboard] copied \(text.utf8.count) bytes")
        }
        handlers.clipboardRead = { [weak self] in
            guard self?.config.clipboardAccess == .readWrite else { print("[clipboard] read refused"); return nil }
            print("[clipboard] read")
            return NSPasteboard.general.string(forType: .string) ?? ""
        }
        handlers.exit = { [weak self] code in
            print("[pty] shell exited with code \(code)")
            self?.closeConfirmed = true // nothing left to confirm
            self?.window?.close()
        }
        var options = TerminalSession.Options()
        options.scrollback = config.scrollbackLimit
        options.cursorStyle = config.cursorStyle
        options.cursorBlink = config.cursorBlink
        do {
            let session = try TerminalSession(command: shell, size: Self.ptySize(g), options: options, handlers: handlers)
            self.session = session
            terminalView.session = session
            window.title = shellName
            print("[pty] spawned \(shell.path) as \(shell.arguments.joined(separator: " ")) pid=\(session.pid) size=\(g.cols)x\(g.rows) cwd=\(shell.workingDirectory ?? "-")")
        } catch {
            print("[pty] \(error)")
        }
    }

    var currentDirectory: String? { session?.currentDirectory }
    var runningProgram: String? { session?.runningProgram }

    /// Applies the tab's (re)loaded profile, with its command-line overrides on top. Font,
    /// colours, background opacity and blur, padding, key bindings and Option-as-Meta update live; scrollback size and the
    /// default cursor apply to new tabs.
    func apply(_ profile: Config) {
        profileConfig = profile
        let newConfig = ConfigOverrides.applied(overrides, to: profile)
        config = newConfig
        terminalView.renderer.palette = newConfig.palette
        applyBackground()
        terminalView.optionAsMeta = newConfig.optionAsMeta
        applyFontSize()
        terminalView.keyBindings = newConfig.keyBindings
    }

    /// `lite set-option`: adds/replaces command-line overrides and applies them now. An
    /// explicit font size replaces any zoom.
    func setOverrides(_ new: [String: TOMLValue]) {
        overrides.merge(new) { $1 }
        if new["font-size"] != nil { fontSizeAdjustment = 0 }
        apply(profileConfig)
    }

    // MARK: - Font size (View > Increase Size / Decrease Size / Reset Size)

    /// Points added to the profile's `font-size` in this tab (0 = Reset Size). Kept when
    /// the config reloads, so editing the config doesn't undo a zoom.
    private var fontSizeAdjustment: Double = 0
    private static let fontSizeRange = 4.0...200.0

    /// The profile's font size plus this tab's adjustment.
    private var fontSize: Double {
        min(max(config.fontSize + fontSizeAdjustment, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }

    /// Font and padding (`'1em'` follows the font size) at the adjusted size. The window
    /// keeps its size; the grid gets more or fewer cells and the text re-wraps.
    private func applyFontSize() {
        var adjusted = config
        adjusted.fontSize = fontSize
        terminalView.setFont(adjusted.makeFont().0)
        terminalView.padding = adjusted.windowPaddingPoints.map { CGFloat($0) }
    }

    private func changeFontSize(to size: Double) {
        let clamped = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        fontSizeAdjustment = clamped - config.fontSize
        applyFontSize()
    }

    @objc func increaseFontSize(_ sender: Any?) { changeFontSize(to: fontSize.rounded(.down) + 1) }
    @objc func decreaseFontSize(_ sender: Any?) { changeFontSize(to: fontSize.rounded(.up) - 1) }
    @objc func resetFontSize(_ sender: Any?) { changeFontSize(to: config.fontSize) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(increaseFontSize(_:)): fontSize < Self.fontSizeRange.upperBound
        case #selector(decreaseFontSize(_:)): fontSize > Self.fontSizeRange.lowerBound
        case #selector(resetFontSize(_:)): fontSizeAdjustment != 0
        default: true
        }
    }

    // MARK: - Resizing

    /// The screen resizes at once, but the program hears about it (SIGWINCH) at most every
    /// `programResizeInterval`, ending with the final size. Bursts of resizes (zooming with a
    /// held key, dragging the window edge) otherwise make bash's readline reprint a
    /// multi-line prompt: a SIGWINCH that lands while it's redrawing for the previous one
    /// makes it redraw the whole prompt below the old one.
    private static let programResizeInterval: Duration = .milliseconds(100)
    private var pendingProgramSize: PTYProcess.Size?
    private var lastProgramResize: ContinuousClock.Instant?
    private var programResizeScheduled = false

    private func gridDidResize(_ g: TerminalView.GridGeometry) {
        guard let session else { return } // not started yet: start() uses the latest size
        let size = Self.ptySize(g)
        session.resizeScreen(size)
        pendingProgramSize = size
        guard !programResizeScheduled else { return } // the scheduled one sends the latest size
        let earliest = (lastProgramResize ?? .now - Self.programResizeInterval) + Self.programResizeInterval
        if earliest <= .now {
            flushProgramResize()
        } else {
            programResizeScheduled = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(until: earliest, clock: .continuous)
                self?.programResizeScheduled = false
                self?.flushProgramResize()
            }
        }
    }

    private func flushProgramResize() {
        guard let session, let size = pendingProgramSize else { return }
        pendingProgramSize = nil
        lastProgramResize = .now
        session.resizeProgram(size)
    }

    private static func ptySize(_ g: TerminalView.GridGeometry) -> PTYProcess.Size {
        PTYProcess.Size(cols: UInt16(clamping: g.cols), rows: UInt16(clamping: g.rows),
                        pixelWidth: UInt16(clamping: g.pixelWidth), pixelHeight: UInt16(clamping: g.pixelHeight))
    }

    // MARK: - Tabs

    /// Cmd-T, and the "+" button in the tab bar (AppKit shows it when this is implemented).
    /// The new tab starts in home, or in this tab's directory with `inherit-working-directory`.
    override func newWindowForTab(_ sender: Any?) {
        // The focused tab's directory only with `inherit-working-directory` (default profile).
        let inherit = (NSApp.delegate as? AppDelegate)?.configFile.defaultProfile.inheritWorkingDirectory ?? false
        addTab(directory: inherit ? currentDirectory : nil)
    }

    /// Opens a tab next to this one running `command` (see `start`), or the default.
    @discardableResult
    func addTab(directory: String? = nil, command: String? = nil, title: String? = nil,
                profile: String? = nil, overrides: [String: TOMLValue] = [:]) -> TerminalWindowController? {
        guard let window, let delegate = NSApp.delegate as? AppDelegate else { return nil }
        let controller = delegate.makeController(frame: window.frame, profile: profile, overrides: overrides)
        guard let newWindow = controller.window else { return nil }
        window.addTabbedWindow(newWindow, ordered: .above)
        newWindow.makeKeyAndOrderFront(nil)
        Self.remeasureTabs(newWindow.tabbedWindows ?? [])
        controller.start(directory: directory, command: command, title: title)
        return controller
    }

    /// Cmd-1…8 select that tab; Cmd-9 the last one (menu item tags 1…9).
    @objc func selectTabByNumber(_ sender: NSMenuItem) { selectTab(number: sender.tag) }

    /// Tab `number` (1-based) in this window; 9 = the last one.
    func selectTab(number: Int) {
        guard let tabs = window?.tabbedWindows ?? window.map({ [$0] }), !tabs.isEmpty else { return }
        let index = number == 9 ? tabs.count - 1 : number - 1
        guard tabs.indices.contains(index) else { return }
        tabs[index].makeKeyAndOrderFront(nil)
    }

    /// Cmd-Shift-W: close every tab in this window.
    @objc func closeWindowGroup(_ sender: Any?) {
        let windows = window?.tabbedWindows ?? window.map { [$0] } ?? []
        windows.forEach { $0.performClose(sender) }
    }

    // MARK: - Closing

    /// Closes the tab without asking, even if a program is running (control interface).
    func closeWithoutConfirmation() {
        closeConfirmed = true
        window?.close()
    }

    /// Confirm before closing a tab that's running something other than its shell.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closeConfirmed, let program = runningProgram else { return true }
        let alert = NSAlert()
        alert.messageText = "Close this tab?"
        alert.informativeText = "\(program) is still running. Closing the tab will end it."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                self?.closeConfirmed = true
                sender.close()
            }
        }
        return false
    }

    /// Selecting this tab (or its window) clears its bell notification.
    func windowDidBecomeKey(_ notification: Notification) {
        Notifier.shared.tabDidFocus(tabID)
    }

    /// A blurred window's flat edge has to be set again after it appears (see `WindowBlur`).
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, window.occlusionState.contains(.visible) else { return }
        WindowBlur.windowDidAppear(window)
    }

    /// Full screen hides the title bar (and changes whether the tab bar is shown), and the
    /// tabs that aren't selected get no layout pass: re-measure the whole window.
    func windowDidEnterFullScreen(_ notification: Notification) { remeasureTabGroup(); applyBackground() }
    func windowDidExitFullScreen(_ notification: Notification) { remeasureTabGroup(); applyBackground() }

    /// Every tab in this window (after View › Show/Hide Tab Bar, full screen…).
    func remeasureTabGroup() {
        guard let window else { return }
        Self.remeasureTabs(window.tabbedWindows ?? [window])
    }

    func windowWillClose(_ notification: Notification) {
        Notifier.shared.tabDidClose(tabID)
        if let window { WindowBlur.forget(window) }
        session?.terminate()
        onClose?()
        // The window has already left its tab group here, so re-measure every window.
        Self.remeasureTabs(NSApp.windows.filter { $0 !== window })
    }

    /// The tab bar appears with the second tab and disappears with the last but one, which
    /// changes how much of each tab's window it covers. Tabs that aren't selected get no
    /// layout pass then (or when they're shown again), so their top rows ended up under the
    /// tab bar: re-measure them all twice, once AppKit has updated the bar and again once its
    /// animation has finished. (Not KVO on `contentLayoutRect`: observing an NSWindow swaps its
    /// class for a generated subclass, which broke dragging windows by the title bar.)
    static func remeasureTabs(_ windows: [NSWindow]) {
        Task { @MainActor in
            remeasureNow(windows)
            try? await Task.sleep(for: .milliseconds(350))
            remeasureNow(windows)
        }
    }

    private static func remeasureNow(_ windows: [NSWindow]) {
        for case let c as TerminalWindowController in windows.map(\.windowController) {
            c.terminalView.updateGeometry()
        }
    }
}

extension RGB {
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
