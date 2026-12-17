import Foundation

/// The native Watch uses the host's composer, never a raw paste followed by a separate Enter.
public enum SshAgentReply {
    private static let unconfirmed = SshFailure("submit-unconfirmed", "Delivery was not confirmed. Check the conversation before sending again.")

    /// Match the protocol's sessionBinding (packages/protocol/live-session.ts).
    public static func scope(pane: [String: Any], lifetime: String?) -> String? {
        guard let lifetime, !lifetime.isEmpty, let paneID = pane["pane_id"] as? String, !paneID.isEmpty,
              let terminal = pane["terminal_id"] as? String, !terminal.isEmpty,
              let agent = pane["agent"] as? String, !agent.isEmpty,
              let session = pane["agent_session"] as? [String: Any], session["agent"] as? String == agent,
              let kind = session["kind"] as? String, let source = session["source"] as? String,
              !source.isEmpty, source != "ovis:opencode-last-seen",
              let value = session["value"] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let sources = ["claude": "ovis:claude", "codex": "ovis:codex", "opencode": "herdr:opencode"]
        if let expected = sources[agent], source != expected { return nil }
        if source == "ovis:claude" || source == "ovis:codex" {
            guard source == sources[agent], kind == "id", session["selection"] is String else { return nil }
        }
        var fields = [agent, kind, source, value]
        if let selection = session["selection"] {
            guard let selection = selection as? String, !selection.isEmpty,
                  selection.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
            fields.append(selection)
        }
        func json(_ strings: [String]) -> String? {
            (try? JSONSerialization.data(withJSONObject: strings, options: [.withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) }
        }
        guard let sessionKey = json(fields), let paneKey = json([terminal, agent, sessionKey]) else { return nil }
        return json([lifetime, paneID, paneKey])
    }

    static func frame(pane: String, agent: String, scope: String, words: String, command: UUID) throws -> [String: Any] {
        var text = words.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        while text.last == "\n" { text.removeLast() }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SshFailure("invalid-submit", "Nothing to send") }
        var result: [String: Any] = [
            "type": "submit", "id": 1, "pane_id": pane, "text": text,
            "payload": text.replacingOccurrences(of: "\n", with: "\r"), "delivery": "immediate",
            "agent_only": true, "command_key": command.uuidString.lowercased(),
        ]
        // These editors expose a host-verified session token that the composer can use at the write boundary.
        if ["codex", "claude", "opencode"].contains(agent) { result["expected_target"] = scope }
        return result
    }

    public static func send(on tunnel: SshTunnel, pane: String, agent: String, scope: String,
                            words: String, command: UUID, browser: UUID) async throws {
        let frame = try frame(pane: pane, agent: agent, scope: scope, words: words, command: command)
        let request = try await tunnel.composerSocketRequest(receipt: browser)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        try await withTaskCancellationHandler {
            try await exchange(socket, pane: pane, agent: agent, scope: scope, frame: frame)
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private static func exchange(_ socket: URLSessionWebSocketTask, pane: String, agent: String,
                                 scope: String, frame: [String: Any]) async throws {
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        var attached = false
        var submitted = false
        do {
            while true {
                let message = try await socket.receive()
                guard case .string(let text) = message,
                      let row = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                switch row["type"] as? String {
                case "snapshot" where !attached:
                    let features = Set(row["features"] as? [String] ?? [])
                    guard ["submit", "agent-only", "input-ready"].allSatisfy(features.contains),
                          frame["expected_target"] == nil || features.contains("session-target") else {
                        throw SshFailure("unsupported", "This PC cannot send safely from the Watch. Use Ovis on the iPhone.")
                    }
                    let snapshot = row["snapshot"] as? [String: Any]
                    let current = (snapshot?["panes"] as? [[String: Any]])?.first { $0["pane_id"] as? String == pane }
                    guard let current, current["agent"] as? String == agent,
                          Self.scope(pane: current, lifetime: snapshot?["herdr_lifetime"] as? String) == scope else {
                        throw SshFailure("target-changed", "The agent session changed. Go back and reopen it before sending.")
                    }
                    try await write(["type": "attach", "pane_id": pane, "cols": 80, "rows": 24, "keep_size": true], socket)
                    attached = true
                case "input-ready" where attached && !submitted && row["pane_id"] as? String == pane && row["ready"] as? Bool != false:
                    try Task.checkCancellation()
                    submitted = true
                    try await write(frame, socket)
                case "submit-result" where submitted && row["id"] as? Int == 1 && row["pane_id"] as? String == pane:
                    try receipt(row)
                    return
                case "role-ack" where row["mode"] as? String == "observe":
                    throw submitted ? unconfirmed : SshFailure("read-only", "This pane can only be watched.")
                case "error" where row["operation"] as? String != "session.snapshot"
                    && (row["pane_id"] == nil || row["pane_id"] as? String == pane):
                    throw submitted ? unconfirmed : SshFailure("agent-not-ready", "The PC refused to open the agent for input.")
                default: break
                }
            }
        } catch let failure as SshFailure {
            throw failure
        } catch {
            throw submitted ? unconfirmed : SshFailure("unreachable", "The PC did not accept the connection. Nothing was sent.")
        }
    }

    static func receipt(_ row: [String: Any]) throws {
        if row["ok"] as? Bool == true, row["pending"] == nil { return }
        let refusedBeforeInput: Set = ["agent_blocked", "agent_not_ready", "attach_held", "input_draft", "input_not_ready",
                                       "invalid_submit_text", "pending_target_changed", "read_only", "session_target_unsupported", "submit_timeout"]
        guard row["ok"] as? Bool == false, let code = row["code"] as? String, refusedBeforeInput.contains(code) else { throw unconfirmed }
        throw SshFailure(code, row["message"] as? String ?? "The PC refused the message. Nothing was sent.")
    }

    private static func write(_ frame: [String: Any], _ socket: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: frame)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
