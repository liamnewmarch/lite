import AppKit
import TermCore

/// Runs Lite's commands (`LiteCommand`) for key bindings (`'cmd+shift+t' = 'new-tab:Work'`),
/// as the matching menu item would, for the tab `view` is in.
@MainActor
enum CommandPerformer {
    static func perform(_ command: LiteCommand, in view: TerminalView) {
        let window = view.window
        let controller = window?.windowController as? TerminalWindowController
        let app = NSApp.delegate as? AppDelegate
        switch command {
        case .newWindow(nil): app?.newWindow(nil)
        case .newWindow(let profile?): _ = app?.newWindow(command: nil, profile: profile)
        case .newTab(nil):
            if let controller { controller.newWindowForTab(nil) } else { app?.newWindowForTab(nil) }
        case .newTab(let profile?): app?.newTab(profile: profile)
        case .closeTab: window?.performClose(nil)
        case .closeWindow: controller?.closeWindowGroup(nil)
        case .previousTab: window?.selectPreviousTab(nil)
        case .nextTab: window?.selectNextTab(nil)
        case .selectTab(let n): controller?.selectTab(number: n)
        case .lastTab: controller?.selectTab(number: 9)
        case .increaseFontSize: controller?.increaseFontSize(nil)
        case .decreaseFontSize: controller?.decreaseFontSize(nil)
        case .resetFontSize: controller?.resetFontSize(nil)
        case .copy: view.copy(nil)
        case .paste: view.paste(nil)
        case .selectAll: view.selectAll(nil)
        case .clear: view.clearScrollbackAndScreen(nil)
        case .find: view.openFind(nil)
        case .findNext: view.findNextMatch(nil)
        case .findPrevious: view.findPreviousMatch(nil)
        case .useSelectionForFind: view.useSelectionForFind(nil)
        case .openSettings: app?.openSettings(nil)
        case .reloadConfig: app?.reloadConfig(nil)
        case .toggleFullScreen: window?.toggleFullScreen(nil)
        case .toggleDebugOverlay: view.toggleDebugOverlay(nil)
        case .commandPalette: view.toggleCommandPalette(nil)
        case .quit: NSApp.terminate(nil)
        }
    }
}

extension TerminalView {
    /// Edit › Clear (Cmd-K) and the `clear` command: empties the scrollback and the screen,
    /// keeping the cursor's line (the shell's prompt) at the top. The program isn't told.
    /// Beeps on the alternate screen (vim, htop…), which it leaves alone.
    @objc func clearScrollbackAndScreen(_ sender: Any?) {
        guard let session, session.engine.clearScrollbackAndScreen() else {
            NSSound.beep()
            return
        }
        selection = nil
        setNeedsRender()
    }
}
