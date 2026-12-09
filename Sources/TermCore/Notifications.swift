import Foundation

/// A desktop notification a program asked for: OSC 777 (`notify;title;body`, from
/// urxvt) or OSC 9 (iTerm2's form, a body only). Cleaned and capped, so a program can't
/// post megabytes of text or escape sequences.
public struct TerminalNotification: Sendable, Equatable {
    public var title: String?
    public var body: String

    public static let maxTitle = 256
    public static let maxBody = 1024

    public init(title: String?, body: String) {
        let t = title.map { Self.clean($0, max: Self.maxTitle) }
        self.title = t?.isEmpty == true ? nil : t
        self.body = Self.clean(body, max: Self.maxBody)
    }

    /// OSC 9's text as a notification. ConEmu uses `9;<number>;…` for other things
    /// (`4;…` is a progress report, `9;…` a directory), so those aren't notifications;
    /// neither is an empty one.
    public static func osc9(_ text: String) -> TerminalNotification? {
        if text.prefixMatch(of: #/\d+;/#) != nil { return nil }
        let n = TerminalNotification(title: nil, body: text)
        return n.body.isEmpty ? nil : n
    }

    /// Without control characters (C0, DEL, C1), trimmed, at most `max` characters.
    static func clean(_ s: String, max: Int) -> String {
        let kept = s.unicodeScalars.filter { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) }
        var out = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        if out.count > max { out = String(out.prefix(max - 1)) + "…" }
        return out
    }
}

/// What a bell or a program's notification does in a tab: beep, post a notification,
/// and/or bounce the Dock icon. Pure, so the rules are tested.
public enum NotificationPolicy {
    public enum Event: Sendable { case bell, program }

    public struct Action: Sendable, Equatable {
        public var beep = false
        public var post = false
        public var bounce = false
        public init(beep: Bool = false, post: Bool = false, bounce: Bool = false) {
            self.beep = beep
            self.post = post
            self.bounce = bounce
        }
    }

    /// - tabFocused: Lite is active and this is the tab you're looking at.
    /// - appActive: Lite is the frontmost app (the Dock icon bounces only when it isn't).
    public static func decide(_ event: Event, tabFocused: Bool, appActive: Bool,
                              notifications: Bool, notifyOnBell: Bool) -> Action {
        switch event {
        case .bell:
            // In the tab you're looking at, or with bell notifications off, a bell just beeps.
            guard notifications, notifyOnBell, !tabFocused else { return Action(beep: true) }
            return Action(post: true, bounce: !appActive)
        case .program:
            // A program asked explicitly, so it shows even in the focused tab.
            guard notifications else { return Action() }
            return Action(post: true, bounce: !appActive)
        }
    }
}
