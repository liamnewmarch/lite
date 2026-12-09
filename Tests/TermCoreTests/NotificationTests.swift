import Foundation
import Synchronization
import Testing
@testable import TermCore

@Suite struct TerminalNotificationTests {
    @Test func osc9() {
        #expect(TerminalNotification.osc9("Build done") == TerminalNotification(title: nil, body: "Build done"))
        #expect(TerminalNotification.osc9("4;1;50") == nil)      // progress report
        #expect(TerminalNotification.osc9("9;/Users/x") == nil)  // ConEmu: current directory
        #expect(TerminalNotification.osc9("") == nil)
        #expect(TerminalNotification.osc9("  ") == nil)
        #expect(TerminalNotification.osc9("v4; not a subcommand")?.body == "v4; not a subcommand")
    }

    @Test func cleaned() {
        let n = TerminalNotification(title: "T\u{1B}[31mitle\u{07}", body: "a\u{0}b\u{9B}c\n")
        #expect(n.title == "T[31mitle" && n.body == "abc")
        #expect(TerminalNotification(title: "", body: "x").title == nil)
        let long = TerminalNotification(title: nil, body: String(repeating: "é", count: 5000)).body
        #expect(long.count == TerminalNotification.maxBody && long.hasSuffix("…"))
    }
}

@Suite struct NotificationPolicyTests {
    private func bell(focused: Bool, active: Bool, on: Bool = true, onBell: Bool = true) -> NotificationPolicy.Action {
        NotificationPolicy.decide(.bell, tabFocused: focused, appActive: active, notifications: on, notifyOnBell: onBell)
    }
    private func program(focused: Bool, active: Bool, on: Bool = true, onBell: Bool = true) -> NotificationPolicy.Action {
        NotificationPolicy.decide(.program, tabFocused: focused, appActive: active, notifications: on, notifyOnBell: onBell)
    }

    @Test func bells() {
        #expect(bell(focused: true, active: true) == .init(beep: true))
        #expect(bell(focused: false, active: true) == .init(post: true))                 // background tab
        #expect(bell(focused: false, active: false) == .init(post: true, bounce: true))  // another app
        #expect(bell(focused: false, active: false, onBell: false) == .init(beep: true))
        #expect(bell(focused: false, active: false, on: false) == .init(beep: true))
    }

    @Test func programs() {
        #expect(program(focused: true, active: true) == .init(post: true))  // even the focused tab
        #expect(program(focused: false, active: false) == .init(post: true, bounce: true))
        #expect(program(focused: false, active: false, onBell: false) == .init(post: true, bounce: true))
        #expect(program(focused: false, active: false, on: false) == .init())
    }
}

@Suite struct EngineNotificationTests {
    private func feed(_ e: SwiftTermEngine, _ s: String) { Array(s.utf8).withUnsafeBytes { e.feed($0) } }

    @Test func osc777AndOsc9() {
        let got = Mutex<[TerminalNotification]>([])
        let bells = Mutex(0)
        var events = TerminalEngineEvents()
        events.notify = { n in got.withLock { $0.append(n) } }
        events.bell = { bells.withLock { $0 += 1 } }
        let e = SwiftTermEngine(cols: 20, rows: 3, events: events)
        feed(e, "\u{1B}]777;notify;Title;Body;more\u{07}")
        feed(e, "\u{1B}]9;Build done\u{1B}\\")
        feed(e, "\u{1B}]9;4;1;50\u{07}")   // progress: not a notification
        feed(e, "\u{07}")
        #expect(got.withLock { $0 } == [TerminalNotification(title: "Title", body: "Body;more"),
                                         TerminalNotification(title: nil, body: "Build done")])
        #expect(bells.withLock { $0 } == 1)
    }
}
