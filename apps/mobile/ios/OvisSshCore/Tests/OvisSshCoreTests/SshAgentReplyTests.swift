import Foundation
import CryptoKit
import NIOCore
import NIOPosix
import XCTest
@testable import OvisSshCore

final class SshAgentReplyTests: XCTestCase {
    private let pane: [String: Any] = [
        "pane_id": "p1", "terminal_id": "t/1", "agent": "claude",
        "agent_session": ["agent": "claude", "kind": "id", "source": "ovis:claude", "value": "s/1", "selection": "sel"],
    ]

    func testScopeBindsTheRuntimeTerminalAndSession() throws {
        let scope = try XCTUnwrap(SshAgentReply.scope(pane: pane, lifetime: "epoch"))
        XCTAssertEqual(scope, #"["epoch","p1","[\"t/1\",\"claude\",\"[\\\"claude\\\",\\\"id\\\",\\\"ovis:claude\\\",\\\"s/1\\\",\\\"sel\\\"]\"]"]"#)
        XCTAssertNotEqual(scope, SshAgentReply.scope(pane: pane, lifetime: "next"))
        XCTAssertNil(SshAgentReply.scope(pane: pane, lifetime: nil))
        let shell = pane.merging(["agent": NSNull()]) { _, b in b }
        XCTAssertNil(SshAgentReply.scope(pane: shell, lifetime: "epoch"))
    }

    func testPendingAndPartialReceiptsNeverLookSent() {
        XCTAssertNoThrow(try SshAgentReply.receipt(["ok": true]))
        for reply: [String: Any] in [["ok": true, "pending": ["state": "queued"]], ["ok": false, "code": "submit_partial"]] {
            XCTAssertThrowsError(try SshAgentReply.receipt(reply)) { XCTAssertEqual(($0 as? SshFailure)?.kind, "submit-unconfirmed") }
        }
    }

    func testComposerOverTheEphemeralSshGate() async throws {
        let scope = try XCTUnwrap(SshAgentReply.scope(pane: pane, lifetime: "epoch"))
        let heads = Holder<String>()
        let received = Holder<[String]>()
        let snapshot = try Self.frame(["type": "snapshot", "features": ["submit", "agent-only", "input-ready", "session-target"],
                                       "snapshot": ["herdr_lifetime": "epoch", "panes": [pane]]])
        let ready = try Self.frame(["type": "input-ready", "pane_id": "p1", "ready": true])
        let receipt = try Self.frame(["type": "submit-result", "pane_id": "p1", "id": 1, "ok": true])
        let bound = try await ServerBootstrap(group: SshConnection.group).bind(host: "127.0.0.1", port: 0) { channel in
            channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
        }
        let service = Task {
            try await bound.executeThenClose { peers in
                for try await peer in peers {
                    try await peer.executeThenClose { inbound, outbound in
                        var frames = inbound.makeAsyncIterator(), buffer = ByteBuffer()
                        guard let head = try await SshTunnel.readHead(&frames, rest: &buffer) else { return }
                        let headers = String(decoding: head, as: UTF8.self)
                        heads.value = headers
                        guard let key = headers.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") })?.split(separator: " ").last else { return }
                        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                        try await outbound.write(ByteBuffer(string: "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"))
                        try await outbound.write(snapshot)
                        let attach = try await Self.readFrame(&frames, buffer: &buffer)
                        try await outbound.write(ready)
                        let submit = try await Self.readFrame(&frames, buffer: &buffer)
                        received.value = [attach, submit]
                        try await outbound.write(receipt)
                    }
                    return
                }
            }
        }
        let port = try XCTUnwrap(bound.channel.localAddress?.port)
        let tunnel = SshTunnel(gate: "watch-cookie-fixture", port: 0, dialer: { FakeLink(pcPort: port) }, listener: { _ in })
        let command = UUID(), browser = UUID()
        do {
            try await SshAgentReply.send(on: tunnel, pane: "p1", agent: "claude", scope: scope,
                                         words: "ลองดู\nต่อ\n", command: command, browser: browser)
            let head = try XCTUnwrap(heads.value).lowercased()
            XCTAssertTrue(head.contains("get /ws?receipt_resume_id=\(browser.uuidString.lowercased())"))
            XCTAssertFalse(head.contains("watch-cookie-fixture"))
            let frames = try XCTUnwrap(received.value)
            let attach = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frames[0].utf8)) as? [String: Any])
            let submit = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frames[1].utf8)) as? [String: Any])
            XCTAssertEqual(attach["keep_size"] as? Bool, true)
            XCTAssertEqual(submit["expected_target"] as? String, scope)
            XCTAssertEqual(submit["agent_only"] as? Bool, true)
            XCTAssertEqual(submit["command_key"] as? String, command.uuidString.lowercased())
            XCTAssertEqual(submit["payload"] as? String, "ลองดู\rต่อ")
            try await service.value
        } catch {
            await tunnel.close()
            try? await bound.channel.close()
            throw error
        }
        await tunnel.close()
    }

    private static func frame(_ row: [String: Any]) throws -> ByteBuffer {
        let data = try JSONSerialization.data(withJSONObject: row)
        var frame = ByteBuffer()
        frame.writeInteger(UInt8(0x81))
        if data.count < 126 { frame.writeInteger(UInt8(data.count)) }
        else { frame.writeInteger(UInt8(126)); frame.writeInteger(UInt16(data.count)) }
        frame.writeBytes(data)
        return frame
    }

    private static func readFrame<I: AsyncIteratorProtocol>(_ input: inout I, buffer: inout ByteBuffer) async throws -> String where I.Element == ByteBuffer {
        while true {
            let at = buffer.readerIndex
            if let size: UInt8 = buffer.getInteger(at: at + 1), size & 0x80 != 0 {
                let small = Int(size & 0x7f)
                let extra = small == 126 ? 2 : 0
                guard small != 127 else { throw CocoaError(.fileReadCorruptFile) }
                let count = small == 126 ? buffer.getInteger(at: at + 2, as: UInt16.self).map(Int.init) : small
                if let count, buffer.readableBytes >= 6 + extra + count {
                    buffer.moveReaderIndex(forwardBy: 2 + extra)
                    let mask = buffer.readBytes(length: 4)!
                    let bytes = buffer.readBytes(length: count)!.enumerated().map { $0.element ^ mask[$0.offset % 4] }
                    return String(decoding: bytes, as: UTF8.self)
                }
            }
            guard var more = try await input.next() else { throw CocoaError(.fileReadCorruptFile) }
            buffer.writeBuffer(&more)
        }
    }
}
