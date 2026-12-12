import Foundation
import Testing
@testable import TermCore

@Suite struct ControlTests {
    private func tempSocket() -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("lite-test-\(UUID().uuidString.prefix(8)).sock")
    }

    @Test func requestRoundTrip() throws {
        let path = tempSocket()
        let server = try Control.Server(path: path) { request in
            Control.Response(screen: .init(lines: [request.command, request.text ?? ""],
                                           cursor: .init(row: 1, col: 2, visible: true), cols: 80, rows: 24,
                                           title: "t", alternateScreen: false, kittyKeyboardFlags: 1, scrollOffset: 0))
        }
        defer { server.stop() }
        let reply = try Control.send(.init(command: "read-screen", text: "hi\nthere"), path: path)
        #expect(reply.ok)
        #expect(reply.screen?.lines == ["read-screen", "hi\nthere"])
        #expect(reply.screen?.kittyKeyboardFlags == 1)
    }

    @Test func socketIsPrivate() throws {
        let path = tempSocket()
        let server = try Control.Server(path: path) { _ in Control.Response() }
        defer { server.stop() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func noServerIsAnError() {
        #expect(throws: Control.SocketError.self) {
            _ = try Control.send(.init(command: "list"), path: tempSocket(), timeout: 1)
        }
    }

    @Test func stopRemovesTheSocket() throws {
        let path = tempSocket()
        let server = try Control.Server(path: path) { _ in Control.Response() }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

@Suite struct ControlSharingTests {
    private func tempSocket() -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("lite-test-\(UUID().uuidString.prefix(8)).sock")
    }

    /// A second Lite on the same path refuses instead of taking the first one's socket.
    @Test func aLiveSocketIsntTakenOver() throws {
        let path = tempSocket()
        let first = try Control.Server(path: path) { _ in Control.Response(error: "first") }
        defer { first.stop() }
        #expect(throws: Control.SocketError.self) { _ = try Control.Server(path: path) { _ in Control.Response() } }
        #expect(try Control.send(.init(command: "list"), path: path).error == "first")
    }

    /// `stop()` leaves a socket file that another server has since put there.
    @Test func stopLeavesAnotherServersFile() throws {
        let path = tempSocket()
        let old = try Control.Server(path: path) { _ in Control.Response() }
        unlink(path) // as if it had gone stale and been replaced
        let new = try Control.Server(path: path) { _ in Control.Response(error: "new") }
        defer { new.stop() }
        old.stop()
        #expect(try Control.send(.init(command: "list"), path: path).error == "new")
    }
}
