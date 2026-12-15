import AppKit
import TermCore

/// Menus built in code (no nib/storyboard without Xcode). Key equivalents on menu
/// items are how Cmd-T/Cmd-W/Cmd-Q etc. reach the app; actions route through the
/// responder chain (key window → window controller → app delegate).
@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let main = NSMenu()
        main.addItem(submenu(appMenu()))
        main.addItem(submenu(fileMenu()))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(viewMenu()))
        let window = windowMenu()
        main.addItem(submenu(window))
        NSApp.windowsMenu = window   // AppKit adds tab/window items here automatically
        return main
    }

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem()
        item.submenu = menu
        return item
    }

    private static func item(_ title: String, _ action: Selector?, _ key: String = "",
                             _ mods: NSEvent.ModifierFlags = .command, command: LiteCommand? = nil) -> NSMenuItem {
        let item = LiteMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.builtIn = (key, mods)
        if let command { item.identifier = commandID(command) }
        return item
    }

    /// The identifier of the menu item that runs `command`, so key bindings to it can show
    /// their shortcut there.
    static func commandID(_ command: LiteCommand) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("lite.cmd." + command.name)
    }

    private static func appMenu() -> NSMenu {
        let menu = NSMenu(title: "Lite")
        menu.addItem(item("About Lite", #selector(AppDelegate.showAbout(_:))))
        // Its title and action change with the update state (Updater).
        let updates = item("Check for Updates…", nil)
        updates.identifier = updatesID
        menu.addItem(updates)
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(AppDelegate.openSettings(_:)), ",", command: .openSettings))
        // Shown in place of Settings… while Option is held.
        let defaultApp = item("Open Settings in Default App", #selector(AppDelegate.openSettingsInDefaultApp(_:)),
                              ",", [.command, .option])
        defaultApp.isAlternate = true
        menu.addItem(defaultApp)
        menu.addItem(item("Reload Configuration", #selector(AppDelegate.reloadConfig(_:)), ",", [.command, .shift], command: .reloadConfig))
        menu.addItem(.separator())
        let services = NSMenu(title: "Services")
        NSApp.servicesMenu = services
        let servicesItem = item("Services", nil)
        servicesItem.submenu = services
        menu.addItem(servicesItem)
        menu.addItem(.separator())
        menu.addItem(item("Hide Lite", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit Lite", #selector(NSApplication.terminate(_:)), "q", command: .quit))
        return menu
    }

    static let updatesID = NSUserInterfaceItemIdentifier("lite.updates")
    static let profileItemPrefix = "lite.profile."
    static let newWindowWithProfileID = NSUserInterfaceItemIdentifier(profileItemPrefix + "new-window")
    static let newTabWithProfileID = NSUserInterfaceItemIdentifier(profileItemPrefix + "new-tab")

    private static func fileMenu() -> NSMenu {
        let menu = NSMenu(title: "Shell")
        menu.addItem(item("New Window", #selector(AppDelegate.newWindow(_:)), "n", command: .newWindow(profile: nil)))
        menu.addItem(item("New Tab", #selector(NSResponder.newWindowForTab(_:)), "t", command: .newTab(profile: nil)))
        // Profile group: hidden until the config has [[profiles]] (AppDelegate fills it).
        let separator = NSMenuItem.separator()
        separator.identifier = NSUserInterfaceItemIdentifier(profileItemPrefix + "separator")
        separator.isHidden = true
        menu.addItem(separator)
        for (title, id) in [("New Window with Profile", newWindowWithProfileID), ("New Tab with Profile", newTabWithProfileID)] {
            let group = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            group.identifier = id
            group.submenu = NSMenu(title: title)
            group.isHidden = true
            menu.addItem(group)
        }
        menu.addItem(.separator())
        menu.addItem(item("Close Tab", #selector(NSWindow.performClose(_:)), "w", command: .closeTab))
        menu.addItem(item("Close Window", #selector(TerminalWindowController.closeWindowGroup(_:)), "w", [.command, .shift],
                          command: .closeWindow))
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(item("Copy", #selector(NSText.copy(_:)), "c", command: .copy))
        menu.addItem(item("Paste", #selector(NSText.paste(_:)), "v", command: .paste))
        menu.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a", command: .selectAll))
        menu.addItem(.separator())
        menu.addItem(item("Clear", #selector(TerminalView.clearScrollbackAndScreen(_:)), "k", command: .clear))
        menu.addItem(.separator())
        // Find in scrollback (FindBar.swift); the usual Edit › Find submenu and shortcuts.
        let find = NSMenu(title: "Find")
        find.addItem(item("Find…", #selector(TerminalView.openFind(_:)), "f", command: .find))
        find.addItem(item("Find Next", #selector(TerminalView.findNextMatch(_:)), "g", command: .findNext))
        find.addItem(item("Find Previous", #selector(TerminalView.findPreviousMatch(_:)), "g", [.command, .shift],
                          command: .findPrevious))
        find.addItem(item("Use Selection for Find", #selector(TerminalView.useSelectionForFind(_:)), "e",
                          command: .useSelectionForFind))
        let findItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        findItem.submenu = find
        menu.addItem(findItem)
        return menu
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        menu.addItem(item("Command Palette…", #selector(TerminalView.toggleCommandPalette(_:)), "p", [.command, .shift],
                          command: .commandPalette))
        menu.addItem(.separator())
        // Font size, per tab. Cmd-= is the usual Increase Size key (the + key unshifted); a hidden
        // alternate also takes Cmd-+ (Cmd-Shift-=).
        menu.addItem(item("Increase Size", #selector(TerminalWindowController.increaseFontSize(_:)), "=",
                          command: .increaseFontSize))
        let plus = item("Increase Size", #selector(TerminalWindowController.increaseFontSize(_:)), "+")
        plus.isHidden = true
        plus.allowsKeyEquivalentWhenHidden = true
        menu.addItem(plus)
        menu.addItem(item("Decrease Size", #selector(TerminalWindowController.decreaseFontSize(_:)), "-",
                          command: .decreaseFontSize))
        menu.addItem(item("Reset Size", #selector(TerminalWindowController.resetFontSize(_:)), "0", command: .resetFontSize))
        menu.addItem(.separator())
        menu.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control],
                          command: .toggleFullScreen))
        menu.addItem(.separator())
        // Not Cmd-Opt-D: that's macOS's Dock show/hide shortcut, which never reaches apps.
        menu.addItem(item("Toggle Debug Overlay", #selector(TerminalView.toggleDebugOverlay(_:)), "d",
                          [.command, .option, .shift], command: .toggleDebugOverlay))
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Show Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "{", [.command, .shift],
                          command: .previousTab))
        menu.addItem(item("Show Next Tab", #selector(NSWindow.selectNextTab(_:)), "}", [.command, .shift],
                          command: .nextTab))
        let tabs = NSMenu(title: "Select Tab")
        for n in 1...9 {
            let t = item(n == 9 ? "Last Tab" : "Tab \(n)", #selector(TerminalWindowController.selectTabByNumber(_:)), "\(n)",
                         command: n == 9 ? .lastTab : .selectTab(n))
            t.tag = n
            tabs.addItem(t)
        }
        let tabsItem = item("Select Tab", nil)
        tabsItem.submenu = tabs
        menu.addItem(tabsItem)
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }
}

// MARK: - Key bindings in menus

/// A menu item that remembers its built-in shortcut, so key bindings can move or remove it
/// and a config reload can put it back.
final class LiteMenuItem: NSMenuItem {
    var builtIn: (key: String, modifiers: NSEvent.ModifierFlags) = ("", [])
}

extension MainMenu {
    /// Shows the default profile's key bindings in the menus (menus are app-wide; a profile's
    /// own bindings work in its tabs but aren't shown). After each config load:
    /// 1. every item gets its built-in shortcut back;
    /// 2. an item whose shortcut a binding takes for something else loses it (the binding wins
    ///    anyway, since bindings are checked before the menu);
    /// 3. an item for a command gets its binding's shortcut (the last, if there are several).
    static func applyBindings(_ bindings: [KeyBinding]) {
        guard let main = NSApp.mainMenu else { return }
        let items = allItems(in: main)
        for item in items {
            if let item = item as? LiteMenuItem {
                item.keyEquivalent = item.builtIn.key
                item.keyEquivalentModifierMask = item.builtIn.modifiers
            } else if item.identifier?.rawValue.hasPrefix("lite.cmd.") == true {
                item.keyEquivalent = "" // profile entries have no shortcut of their own
            }
        }
        var actions: [Shortcut: KeyBinding.Action] = [:]
        for binding in bindings { actions[Shortcut(binding.trigger)] = binding.action }
        for item in items where !item.keyEquivalent.isEmpty {
            guard let action = actions[Shortcut(item)] else { continue }
            if case .command(let command) = action, item.identifier == commandID(command) { continue }
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
        for binding in bindings {
            guard case .command(let command) = binding.action else { continue }
            let (key, modifiers) = binding.trigger.menuKeyEquivalent
            for item in items where item.identifier == commandID(command) {
                item.keyEquivalent = key
                item.keyEquivalentModifierMask = NSEvent.ModifierFlags(modifiers)
            }
        }
    }

    static func allItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(allItems(in:)) ?? []) }
    }

    /// A shortcut compared the way it's typed: an unshifted key plus modifiers (a menu's "{"
    /// with Shift is Shift-[ on a US keyboard, as `keybind` writes it).
    struct Shortcut: Hashable {
        var key: String
        var modifiers: NSEvent.ModifierFlags.RawValue

        init(_ chord: KeyChord) {
            let (key, modifiers) = chord.menuKeyEquivalent
            self.key = key.lowercased()
            self.modifiers = NSEvent.ModifierFlags(modifiers).rawValue
        }

        init(_ item: NSMenuItem) {
            var key = item.keyEquivalent
            var flags = item.keyEquivalentModifierMask.intersection([.command, .control, .option, .shift])
            if key != key.lowercased() { key = key.lowercased(); flags.insert(.shift) } // "T" = Shift-T
            if let base = KeyChord.unshifted[key], flags.contains(.shift) { key = base }
            self.key = key
            self.modifiers = flags.rawValue
        }

    }
}

/// Lite's modifiers ↔ AppKit's, for key bindings and menus.
extension NSEvent.ModifierFlags {
    private static let pairs: [(NSEvent.ModifierFlags, KeyChord.Modifiers)] =
        [(.command, .command), (.control, .control), (.option, .option), (.shift, .shift)]

    init(_ m: KeyChord.Modifiers) {
        self = Self.pairs.reduce(into: []) { f, p in if m.contains(p.1) { f.insert(p.0) } }
    }

    var keyChordModifiers: KeyChord.Modifiers {
        Self.pairs.reduce(into: []) { m, p in if contains(p.0) { m.insert(p.1) } }
    }
}
