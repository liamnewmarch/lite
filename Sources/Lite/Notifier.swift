import AppKit
import TermCore
import UserNotifications

/// macOS notifications for bells and programs' notifications (OSC 9/777), and the Dock
/// bounce. What happens for each event is `NotificationPolicy` (TermCore); this posts
/// them and brings the right window and tab forward when one is clicked.
///
/// Notifications are silent (the beep is only for the tab you're looking at). A tab's
/// notifications are grouped (`threadIdentifier`), and its bells share one identifier, so
/// repeated bells update one notification instead of stacking.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// At most one program notification per tab per this many seconds; extras are dropped.
    private static let programInterval: TimeInterval = 1
    private var lastProgramPost: [Int: Date] = [:]

    private var center: UNUserNotificationCenter { .current() }
    /// `UNUserNotificationCenter` raises an exception outside an app bundle (e.g. the binary
    /// in `.build`), so there it's never touched: bells beep, nothing is posted.
    private let available = Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"

    /// Becomes the notification centre's delegate. Call before launching finishes, so a click
    /// that launches or activates Lite is delivered.
    func install() {
        guard available else { return }
        center.delegate = self
    }

    /// Asks once for permission; macOS only prompts the first time and remembers the answer
    /// per bundle id.
    func requestPermission() {
        guard available else { return }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            print("[notifications] authorized: \(granted)\(error.map { " (\($0.localizedDescription))" } ?? "")")
        }
    }

    /// A bell or a program's notification in `tab`: beeps, posts and bounces as the policy
    /// says for that tab's settings and whether you're looking at it.
    func handle(_ event: NotificationPolicy.Event, _ notification: TerminalNotification? = nil,
                in tab: TerminalWindowController) {
        let appActive = NSApp.isActive
        let action = NotificationPolicy.decide(event, tabFocused: appActive && tab.window?.isKeyWindow == true,
                                               appActive: appActive, notifications: tab.config.notifications,
                                               notifyOnBell: tab.config.notifyOnBell)
        if action.beep { NSSound.beep() }
        if action.post, available { post(event, notification, in: tab) }
        if action.bounce { NSApp.requestUserAttention(.informationalRequest) } // bounces once
    }

    private func post(_ event: NotificationPolicy.Event, _ notification: TerminalNotification?,
                      in tab: TerminalWindowController) {
        let tabTitle = tab.window?.title ?? "Lite"
        let content = UNMutableNotificationContent()
        let identifier: String
        switch (event, notification) {
        case (.program, let n?):
            let now = Date()
            if let last = lastProgramPost[tab.tabID], now.timeIntervalSince(last) < Self.programInterval {
                print("[notify] program tab \(tab.tabID) dropped (too frequent)")
                return
            }
            lastProgramPost[tab.tabID] = now
            if let title = n.title {
                content.title = title
                content.subtitle = tabTitle
            } else {
                content.title = tabTitle
            }
            content.body = n.body
            identifier = UUID().uuidString
        default:
            content.title = tabTitle
            content.body = "Bell"
            identifier = Self.bellIdentifier(tab.tabID)
        }
        content.threadIdentifier = "tab-\(tab.tabID)"
        content.userInfo = ["tab": tab.tabID]
        // No sound: the beep is only for the tab you're looking at.
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { error in
            if let error { print("[notify] failed: \(error.localizedDescription)") }
        }
        print("[notify] \(event == .bell ? "bell" : "program") tab \(tab.tabID)")
    }

    /// The tab is in front now: its bell notification has done its job.
    func tabDidFocus(_ tabID: Int) {
        guard available else { return }
        center.removeDeliveredNotifications(withIdentifiers: [Self.bellIdentifier(tabID)])
    }

    func tabDidClose(_ tabID: Int) {
        lastProgramPost[tabID] = nil
    }

    private static func bellIdentifier(_ tabID: Int) -> String { "bell-\(tabID)" }

    // MARK: - UNUserNotificationCenterDelegate

    /// Show them while Lite is frontmost too (a background tab's bell, or a program's
    /// notification in the tab you're looking at).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    /// Clicked: bring that tab's window forward (which also selects the native tab).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let tabID = response.notification.request.content.userInfo["tab"] as? Int
        await MainActor.run { Self.focus(tabID: tabID) }
    }

    private static func focus(tabID: Int?) {
        NSApp.activate()
        guard let tabID, let window = (NSApp.delegate as? AppDelegate)?.controllers
            .first(where: { $0.tabID == tabID })?.window else { return } // the tab has closed
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}
