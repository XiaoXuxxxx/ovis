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

    func testReceiptsDistinguishDeliveryAcceptanceAndUncertainty() throws {
        XCTAssertEqual(try SshAgentReply.receipt(["ok": true]), .sent)
        XCTAssertEqual(try SshAgentReply.receipt(["ok": true, "typed_now": true], queued: true), .sent)
        XCTAssertEqual(try SshAgentReply.receipt(["ok": true], queued: true), .accepted)
        XCTAssertEqual(try SshAgentReply.receipt(["ok": true, "replayed": true]), .accepted)
        XCTAssertEqual(try SshAgentReply.receipt(["ok": true, "pending": ["state": "held"]]), .held)
        for reply: [String: Any] in [["ok": true, "pending": ["state": "uncertain"]],
                                     ["ok": true, "pending": ["state": "queued", "request_id": 2]],
                                     ["ok": false, "code": "submit_partial"], ["ok": false, "code": "pasted_not_sent"]] {
            XCTAssertThrowsError(try SshAgentReply.receipt(reply)) { XCTAssertEqual(($0 as? SshFailure)?.kind, "submit-unconfirmed") }
        }
    }

    private let features: Set<String> = ["submit", "agent-only", "input-ready", "session-target", "pending-input", "pending-target", "input-receipt"]

    func testNoRosterOrLiveSessionIsRequiredToAskTheComposer() async throws {
        for agent in ["pi", "claude", "codex", "opencode", "hermes", "devin"] {
            try await checkComposer(agent: agent, rosterPane: ["pane_id": "p1", "agent": agent])
        }
    }

    func testUsesLiveSelectionsWithoutAPreflightAndQueuesWorkingAgents() async throws {
        for agent in ["claude", "codex", "opencode", "pi", "devin"] {
            var live: [String: Any] = ["pane_id": "p1", "terminal_id": "t/1", "agent": agent]
            if agent == "opencode" {
                live["agent_session"] = ["agent": agent, "kind": "id", "source": "herdr:opencode", "value": "s/1"]
            } else if agent == "claude" || agent == "codex" {
                live["agent_session"] = ["agent": agent, "kind": "id", "source": "ovis:\(agent)", "value": "s/1", "selection": "sel"]
            }
            let target = SshAgentReply.scope(pane: live, lifetime: "epoch")
            if agent != "pi" && agent != "devin" { XCTAssertNotNil(target) }
            try await checkComposer(agent: agent, rosterPane: live, expected: agent == "opencode" ? nil : target)
            live["agent_status"] = "working"
            try await checkComposer(agent: agent, rosterPane: live, queued: true, expected: target)
        }
    }

    func testCodexCommandAndImageUseTheHostGuardInsteadOfAPlainTextTarget() throws {
        let current: [String: Any] = ["pane_id": "p1", "terminal_id": "t1", "agent": "codex",
            "agent_session": ["agent": "codex", "kind": "id", "source": "ovis:codex", "value": "s1", "selection": "sel"]]
        for words in ["/plan", "/resume", "see photo.png", "read @file"] {
            let frame = try SshAgentReply.frame(pane: "p1", agent: "codex", scope: "", action: .text(words, UUID()),
                                                snapshot: ["herdr_lifetime": "epoch", "panes": [current]], features: features)
            XCTAssertEqual(frame["expected_target"] != nil, words == "/plan", words)
            XCTAssertEqual(frame["agent_only"] as? Bool, true)
        }
    }

    func testRefusesShellReplacementStaleSessionAndUnsafeBridge() throws {
        func make(_ current: [String: Any], displayed: String = "", without feature: String = "") throws -> [String: Any] {
            try SshAgentReply.frame(pane: "p1", agent: "claude", scope: displayed, action: .text("hello", UUID()),
                                    snapshot: ["herdr_lifetime": "epoch", "panes": [current]], features: features.subtracting([feature]))
        }
        for current: [String: Any] in [["pane_id": "p1", "agent": NSNull()], ["pane_id": "p1", "agent": "pi"],
                                       ["pane_id": "other", "agent": "claude"]] {
            XCTAssertThrowsError(try make(current)) { XCTAssertEqual(($0 as? SshFailure)?.kind, "target-changed") }
        }
        let old = try XCTUnwrap(SshAgentReply.scope(pane: pane, lifetime: "previous"))
        XCTAssertThrowsError(try make(pane, displayed: old)) { XCTAssertEqual(($0 as? SshFailure)?.kind, "target-changed") }
        for feature in ["agent-only", "session-target", "input-ready", "submit"] {
            XCTAssertThrowsError(try make(pane, without: feature)) { XCTAssertEqual(($0 as? SshFailure)?.kind, "unsupported") }
        }
    }

    func testStopUsesTheComposerWithoutARosterBinding() async throws {
        for agent in ["pi", "claude", "codex", "opencode", "omp", "devin"] {
            try await checkComposer(agent: agent, rosterPane: ["pane_id": "p1", "agent": agent, "agent_status": "working"], stop: true)
        }
    }

    func testStopRefusesAChangedOrIdleTarget() throws {
        func stop(_ agent: String?, _ status: String = "working", scope: String = "", without feature: String = "") throws -> [String: Any] {
            var current = pane
            current["agent"] = agent
            current["agent_status"] = status
            return try SshAgentReply.frame(pane: "p1", agent: "claude", scope: scope, action: .stop,
                                           snapshot: ["herdr_lifetime": "epoch", "panes": [current]], features: features.subtracting([feature]))
        }
        XCTAssertThrowsError(try stop(nil))
        XCTAssertThrowsError(try stop("pi"))
        XCTAssertThrowsError(try stop("claude", scope: "old"))
        XCTAssertThrowsError(try stop("claude", "idle")) { XCTAssertEqual(($0 as? SshFailure)?.kind, "agent-idle") }
        XCTAssertThrowsError(try stop("claude", "blocked"))
        XCTAssertThrowsError(try stop("claude", without: "input-receipt"))
        XCTAssertEqual(try stop("claude", "waiting")["stop"] as? Bool, true)
    }

    func testCtrlCNeedsARunningPromptAndCannotRepeatTooSoon() async throws {
        XCTAssertTrue(SshAgentReply.canInterrupt("hermes", screen: " ❯ Ctrl+C to interrupt…\n"))
        XCTAssertTrue(SshAgentReply.canInterrupt("hermes", screen: "☤ ❯ msg=interrupt · /queue · Ctrl+C cancel"))
        XCTAssertFalse(SshAgentReply.canInterrupt("hermes", screen: "❯ Ctrl+C to interrupt…\n❯ typed draft"))
        XCTAssertTrue(SshAgentReply.canInterrupt("grok", screen: "Shift+Tab:mode │ Ctrl+c:cancel │ Ctrl+b:send to bg\n"))
        XCTAssertFalse(SshAgentReply.canInterrupt("grok", screen: "Ctrl+c:cancel\nidle"))
        let tunnel = SshTunnel(gate: "test", port: 0, dialer: { FakeLink(pcPort: 0) }, listener: { _ in })
        try await tunnel.reserveInterrupt("p1")
        try await tunnel.reserveInterrupt("p2")
        do { try await tunnel.reserveInterrupt("p1"); XCTFail("Repeated Ctrl+C") }
        catch let error as SshFailure { XCTAssertEqual(error.kind, "agent-not-ready") }
    }

    func testHostRefusalAfterAttachIsNotRetriedAsTerminalInput() async throws {
        do {
            try await checkComposer(agent: "pi", rosterPane: ["pane_id": "p1", "agent": "pi"], refuse: true)
            XCTFail("A shell must not take a reply")
        } catch let error as SshFailure {
            XCTAssertEqual(error.kind, "agent_not_ready")
        }
    }

    private func checkComposer(agent: String, rosterPane: [String: Any], queued: Bool = false, expected: String? = nil,
                               refuse: Bool = false, stop: Bool = false) async throws {
        let heads = Holder<String>()
        let received = Holder<[String]>()
        let snapshot = try Self.frame(["type": "snapshot", "features": Array(features),
                                       "snapshot": ["herdr_lifetime": "epoch", "panes": [rosterPane]]])
        let ready = try Self.frame(["type": "input-ready", "pane_id": "p1", "ready": true])
        var reply: [String: Any] = ["type": stop ? "input-result" : "submit-result", "pane_id": "p1", "id": 1, "ok": !refuse]
        if queued { reply["pending"] = ["state": "queued", "request_id": 1, "id": "pending-1"] }
        if refuse { reply["code"] = "agent_not_ready" }
        let receipt = try Self.frame(reply)
        let secondReceipt = try Self.frame(["type": "input-result", "pane_id": "p1", "id": 2, "ok": true])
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
                        if stop && agent == "devin" {
                            let next = try await Self.readFrame(&frames, buffer: &buffer)
                            received.value = [attach, submit, next]
                            try await outbound.write(secondReceipt)
                        }
                    }
                    return
                }
            }
        }
        let port = try XCTUnwrap(bound.channel.localAddress?.port)
        let tunnel = SshTunnel(gate: "watch-cookie-fixture", port: 0, dialer: { FakeLink(pcPort: port) }, listener: { _ in })
        let command = UUID(), browser = UUID()
        do {
            let outcome = try await SshAgentReply.send(on: tunnel, pane: "p1", agent: agent, scope: "",
                                                       action: stop ? .stop : .text("ลองดู\nต่อ\n", command), browser: browser)
            XCTAssertEqual(outcome, queued ? .queued : .sent, agent)
            let head = try XCTUnwrap(heads.value).lowercased()
            XCTAssertTrue(head.contains("get /ws?receipt_resume_id=\(browser.uuidString.lowercased())"))
            XCTAssertFalse(head.contains("watch-cookie-fixture"))
            let frames = try XCTUnwrap(received.value)
            let attach = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frames[0].utf8)) as? [String: Any])
            let submit = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frames[1].utf8)) as? [String: Any])
            XCTAssertEqual(attach["keep_size"] as? Bool, true)
            XCTAssertEqual(attach["receipt_resume_id"] as? String, browser.uuidString.lowercased())
            if stop {
                XCTAssertEqual(frames.count, agent == "devin" ? 3 : 2)
                for (index, raw) in frames.dropFirst().enumerated() {
                    let key = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
                    XCTAssertEqual(key["type"] as? String, "input")
                    XCTAssertEqual(key["id"] as? Int, index + 1)
                    XCTAssertEqual(key["text"] as? String, "\u{1b}")
                    XCTAssertEqual(key["stop"] as? Bool, true)
                }
            } else {
                XCTAssertEqual(submit["expected_target"] as? String, queued ? nil : expected, agent)
                XCTAssertEqual(submit["pending_target"] as? String, queued ? expected : nil, agent)
                XCTAssertEqual(submit["queue_agent"] as? String, queued && agent != "devin" ? agent : nil, agent)
                XCTAssertEqual(submit["delivery"] as? String, queued ? "queue" : "immediate", agent)
                XCTAssertEqual(submit["agent_only"] as? Bool, true)
                XCTAssertEqual(submit["command_key"] as? String, command.uuidString.lowercased())
                XCTAssertEqual(submit["payload"] as? String, "ลองดู\rต่อ")
            }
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
