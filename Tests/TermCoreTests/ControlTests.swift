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
