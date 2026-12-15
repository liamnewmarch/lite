import AppKit
import ImageIO
import TermCore
import TOML

/// Carries out control-interface requests (see `Control` and `lite help`) in the app.
@MainActor
enum ControlHandler {
    /// Called on the socket's background queue: runs the request on the main thread
    /// (AppKit) and waits for the result.
    nonisolated static func handleOnMain(_ request: Control.Request) -> Control.Response {
        DispatchQueue.main.sync { MainActor.assumeIsolated { handle(request) } }
    }

    static func handle(_ request: Control.Request) -> Control.Response {
        guard let app = NSApp.delegate as? AppDelegate else { return .failure("Lite isn't ready") }
        let tabs = app.controllers.filter { $0.session != nil }

        func target() -> TerminalWindowController? {
            if let id = request.tab { return tabs.first { $0.tabID == id } }
            return app.keyController ?? tabs.first
        }
        func noTab() -> Control.Response {
            .failure(request.tab.map { "no tab \($0) (see `lite list`)" } ?? "no tabs open")
        }

        switch request.command {
        case "list":
            return Control.Response(tabs: tabs.map(info))

        case "new-window", "new-tab":
            // The default profile can be asked for by name too (nil internally).
            var profile = request.profile
            if let name = profile {
                guard app.configFile.allProfiles.contains(where: { $0.profileName == name }) else {
                    let names = app.configFile.allProfiles.map(\.profileName).joined(separator: ", ")
                    return .failure("no profile \"\(name)\" (profiles: \(names))")
                }
                if name == app.configFile.defaultProfile.profileName { profile = nil }
            }
            // Command-line settings: checked before anything opens.
            let use: ConfigOverrides.Use = request.command == "new-tab" ? .newTab : .newWindow
            let overrides: [String: TOMLValue]
            switch ConfigOverrides.parse(request.options ?? [:], for: use) {
            case .success(let o): overrides = o
            case .failure(let e): return .failure(e.description)
            }
            guard request.command == "new-tab", let anchor = target() else {
                return Control.Response(tab: info(app.newWindow(command: request.run, directory: request.cwd,
                                                                profile: profile, overrides: overrides)))
            }
            let settings = ConfigOverrides.applied(overrides, to: app.configFile.profile(named: profile))
            guard let controller = anchor.addTab(directory: request.cwd ?? (settings.inheritWorkingDirectory ? anchor.currentDirectory : nil),
                                                 command: request.run,
                                                 profile: profile, overrides: overrides) else {
                return .failure("couldn't open a tab")
            }
            return Control.Response(tab: info(controller))

        case "set-option":
            guard let id = request.tab, let tab = tabs.first(where: { $0.tabID == id }) else {
                return .failure(request.tab == nil ? "set-option needs -t ID (it never guesses)" : "no tab \(request.tab!)")
            }
            guard let raw = request.options, !raw.isEmpty else { return .failure("set-option needs settings, e.g. --font-size 18") }
            switch ConfigOverrides.parse(raw, for: .setOption) {
            case .success(let o): tab.setOverrides(o)
            case .failure(let e): return .failure(e.description)
            }
            return Control.Response(tab: info(tab))

        case "get-option":
            guard let tab = target() else { return noTab() }
            let keys = request.keys?.isEmpty == false ? request.keys! : ConfigOverrides.allKeys
            var options: [Control.Option] = []
            for key in keys {
                guard ConfigOverrides.allKeys.contains(key) else {
                    return .failure("\(key): not a setting the command line can read (see `lite help`)")
                }
                options.append(Control.Option(key: key, value: tab.config.settingValue(key).map(ConfigOverrides.render),
                                              source: tab.overrides[key] != nil ? "command line" : "config"))
            }
            return Control.Response(options: options)

        case "send-text":
            guard let tab = target() else { return noTab() }
            guard let text = request.text, !text.isEmpty else { return .failure("no text") }
            // As typed: through the text input path (and the kitty protocol, if on), or into the
            // command palette's search field while it's open, or the find bar's while it has focus.
            if let palette = tab.terminalView.commandPalette {
                palette.insert(text)
            } else if let findBar = tab.terminalView.findBar, findBar.isEditing {
                findBar.insert(text)
            } else {
                tab.terminalView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            return Control.Response()

        case "send-keys":
            guard let tab = target() else { return noTab() }
            let names = request.keys ?? []
            var chords: [KeyChord] = []
            for name in names {
                guard let chord = KeyChord(name) else { return .failure("unrecognised key \"\(name)\"") }
                chords.append(chord)
            }
            for chord in chords {
                guard let (down, up) = KeySynth.events(for: chord, window: tab.window) else {
                    return .failure("can't type \"\(chord)\" (not on a US keyboard)")
                }
                press(down, up, in: tab)
            }
            return Control.Response()

        case "read-screen":
            guard let tab = target() else { return noTab() }
            return Control.Response(screen: screen(tab))

        case "screenshot":
            guard let tab = target() else { return noTab() }
            guard let path = request.path else { return .failure("no file given") }
            guard let image = tab.terminalView.screenshot() else { return .failure("nothing to capture yet") }
            let url = URL(fileURLWithPath: path) as CFURL
            guard let dest = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil) else {
                return .failure("can't write \(path)")
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { return .failure("can't write \(path)") }
            return Control.Response(tab: info(tab))

        case "close":
            guard let id = request.tab, let tab = tabs.first(where: { $0.tabID == id }) else {
                return .failure(request.tab == nil ? "close needs -t ID (it never guesses)" : "no tab \(request.tab!)")
            }
            tab.closeWithoutConfirmation()
            return Control.Response()

        default:
            return .failure("unknown command \"\(request.command)\"")
        }
    }

    /// Delivers a key like AppKit does: Cmd shortcuts are offered to the view (key
    /// bindings) and then the menu; everything else is a key press in the view.
    private static func press(_ down: NSEvent, _ up: NSEvent, in tab: TerminalWindowController) {
        let view = tab.terminalView
        if down.modifierFlags.contains(.command) {
            if !view.performKeyEquivalent(with: down) {
                // A menu shortcut acts on the tab it was sent to (Cmd-= makes that tab's text
                // bigger), through the tab's responder chain: view, window, window controller.
                // Items that aren't per tab (Cmd-N) go through the menu as usual.
                if let item = menuItem(for: down, in: NSApp.mainMenu), let action = item.action,
                   view.tryToPerform(action, with: item) {
                } else {
                    _ = NSApp.mainMenu?.performKeyEquivalent(with: down)
                }
            }
        } else if view.commandPalette != nil || view.findBar != nil, let responder = tab.window?.firstResponder, responder !== view {
            // The command palette's or find bar's field (its field editor) has the keys.
            responder.keyDown(with: down)
            responder.keyUp(with: up)
            return
        } else {
            view.keyDown(with: down)
        }
        view.keyUp(with: up)
    }

    /// The enabled menu item whose shortcut matches `event`, searching submenus.
    private static func menuItem(for event: NSEvent, in menu: NSMenu?) -> NSMenuItem? {
        guard let menu, let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        for item in menu.items {
            if let found = menuItem(for: event, in: item.submenu) { return found }
            if !item.keyEquivalent.isEmpty, item.keyEquivalent.lowercased() == key,
               item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control]) == mods {
                return item
            }
        }
        return nil
    }

    private static func info(_ c: TerminalWindowController) -> Control.TabInfo {
        let first = c.window?.tabbedWindows?.first?.windowController as? TerminalWindowController
        let engine = c.session?.engine
        return Control.TabInfo(id: c.tabID, window: first?.tabID ?? c.tabID, title: c.window?.title ?? "",
                               cols: engine?.cols ?? 0, rows: engine?.rows ?? 0, pid: c.session?.pid,
                               cwd: c.currentDirectory, program: c.runningProgram,
                               focused: c.window?.isKeyWindow ?? false,
                               profile: c.profileName ?? (NSApp.delegate as? AppDelegate)?.config.profileName,
                               options: c.overrides.isEmpty ? nil : c.overrides.mapValues(ConfigOverrides.render))
    }

    private static func screen(_ c: TerminalWindowController) -> Control.Screen {
        let frame = c.terminalView.currentFrame()
        var lines: [String] = []
        for row in 0..<frame.rows {
            var line = ""
            for col in 0..<frame.cols where !frame[col, row].attrs.contains(.wideTrailer) {
                line += frame.text(col: col, row: row) ?? " "
            }
            while line.last == " " { line.removeLast() }
            lines.append(line)
        }
        let modes = c.session?.modes ?? TerminalModes()
        return Control.Screen(lines: lines,
                              cursor: .init(row: frame.cursor.row, col: frame.cursor.col, visible: frame.cursor.visible),
                              cols: frame.cols, rows: frame.rows, title: c.window?.title ?? "",
                              alternateScreen: modes.alternateScreen, kittyKeyboardFlags: modes.kittyKeyboardFlags,
                              scrollOffset: c.session?.engine.viewport.offset ?? 0,
                              modifyOtherKeys: modes.modifyOtherKeys)
    }
}
