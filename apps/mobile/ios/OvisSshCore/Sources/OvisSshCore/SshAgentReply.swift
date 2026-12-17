import Foundation

/// The native Watch uses the host's composer, never a raw paste followed by a separate Enter.
public enum SshAgentReply {
    private static let unconfirmed = SshFailure("submit-unconfirmed", "Delivery was not confirmed. Check the conversation before sending again.")

    public enum Outcome: String { case sent, queued, held, accepted }
    public enum Action { case text(String, UUID), stop }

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

    static func frame(pane: String, agent: String, scope displayed: String, action: Action,
                      snapshot: [String: Any]?, features: Set<String>) throws -> [String: Any] {
        let panes = snapshot?["panes"] as? [[String: Any]]
        guard !agent.isEmpty, let current = panes?.first(where: { $0["pane_id"] as? String == pane }),
              current["agent"] as? String == agent else {
            throw SshFailure("target-changed", "The agent left this pane. Go back and reopen it.")
        }
        // The Watch's display-only roster can lack a binding. Use the composer's live snapshot at Send.
        let live = scope(pane: current, lifetime: snapshot?["herdr_lifetime"] as? String)
        guard displayed.isEmpty || displayed == live else {
            throw SshFailure("target-changed", "The agent session changed. Go back and reopen it.")
        }
        let status = current["agent_status"] as? String
        guard case let .text(words, command) = action else {
            guard status == "working" || status == "waiting" else {
                if status == "idle" || status == "done" { throw SshFailure("agent-idle", "The turn already ended.") }
                throw SshFailure("agent-not-ready", "No running turn to stop. Check the terminal.")
            }
            guard features.contains("input-ready"), features.contains("input-receipt") else {
                throw SshFailure("unsupported", "This PC cannot confirm Stop. Use Ovis on the iPhone.")
            }
            // The composer's Stop is a marked Escape, never user text (web/src/lib/useTypedKeys.ts).
            if agent == "hermes" || agent == "grok" {
                return ["type": "input", "id": 1, "pane_id": pane, "text": "\u{03}"]
            }
            return ["type": "input", "id": 1, "pane_id": pane, "text": "\u{1b}", "stop": true]
        }
        var text = words.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        while text.last == "\n" { text.removeLast() }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SshFailure("invalid-submit", "Nothing to send") }
        var result: [String: Any] = [
            "type": "submit", "id": 1, "pane_id": pane, "text": text,
            "payload": text.replacingOccurrences(of: "\n", with: "\r"), "delivery": "immediate",
            "agent_only": true, "command_key": command.uuidString.lowercased(),
        ]
        let queue = status == "working" || (status == "blocked" && features.contains("terminal-modes"))
        // Like useComposerSends.ts: only selected conversations have a wire target. The host guards all other sends.
        if queue {
            result["delivery"] = "queue"
            if ["codex", "claude", "opencode"].contains(agent) { result["pending_target"] = live }
            // Optional native queue hint (protocol/submit.ts). Other agents use Ovis's ordinary queue.
            if ["agy", "grok", "gemini", "hermes", "pi", "omp", "copilot"].contains(agent) || result["pending_target"] != nil {
                result["queue_agent"] = agent
            }
        } else if agent == "claude" || (agent == "codex" && isCodexText(text)) {
            result["expected_target"] = live
        }
        guard ["submit", "agent-only", "input-ready"].allSatisfy(features.contains),
              !queue || features.contains("pending-input"),
              result["expected_target"] == nil || features.contains("session-target"),
              result["pending_target"] == nil || features.contains("pending-target") else {
            throw SshFailure("unsupported", "This PC cannot send safely from the Watch. Use Ovis on the iPhone.")
        }
        return result
    }

    // Only plain text and /plan can take an immediate Codex target (packages/protocol/submit.ts).
    private static func isCodexText(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == "/plan" ||
            text.range(of: #"(?:^|\s)[!/@$]|\.(?:png|jpe?g|gif|webp|bmp|tiff?|heic|svg)(?![\p{L}\p{N}_])"#,
                       options: [.regularExpression, .caseInsensitive]) == nil
    }

    // Ctrl+C exits an idle Hermes. Read only the actual prompt/footer, never a hint quoted in the chat.
    static func canInterrupt(_ agent: String, screen: String) -> Bool {
        let rows = screen.components(separatedBy: .newlines).reversed()
        if agent == "hermes", let row = rows.first(where: { $0.contains("❯") }), let prompt = row.firstIndex(of: "❯") {
            let hint = row[row.index(after: prompt)...].trimmingCharacters(in: .whitespaces)
            return hint.range(of: #"^(msg=\w+ · .*Ctrl\+C cancel|Ctrl\+C to interrupt(…|\.\.\.))$"#, options: .regularExpression) != nil
        }
        if agent == "grok", let footer = rows.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return footer.split(separator: "│").contains { $0.trimmingCharacters(in: .whitespaces) == "Ctrl+c:cancel" }
        }
        return false
    }

    public static func send(on tunnel: SshTunnel, pane: String, agent: String, scope: String,
                            action: Action, browser: UUID) async throws -> Outcome {
        let request = try await tunnel.composerSocketRequest(receipt: browser)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        return try await withTaskCancellationHandler {
            try await exchange(socket, tunnel: tunnel, pane: pane, agent: agent, scope: scope, action: action, browser: browser)
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private static func exchange(_ socket: URLSessionWebSocketTask, tunnel: SshTunnel, pane: String, agent: String,
                                 scope: String, action: Action, browser: UUID) async throws -> Outcome {
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        let unconfirmed: SshFailure
        switch action {
        case .text: unconfirmed = Self.unconfirmed
        case .stop: unconfirmed = SshFailure("stop-unconfirmed", "Check whether the agent is still working before trying again.")
        }
        var submission: [String: Any]?
        var submitted = false
        var inputID = 1
        do {
            while true {
                let message = try await socket.receive()
                guard case .string(let text) = message,
                      let row = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                switch row["type"] as? String {
                case "snapshot" where submission == nil:
                    submission = try frame(pane: pane, agent: agent, scope: scope, action: action,
                                           snapshot: row["snapshot"] as? [String: Any], features: Set(row["features"] as? [String] ?? []))
                    try await write(["type": "attach", "pane_id": pane, "cols": 80, "rows": 24, "keep_size": true,
                                     "receipt_resume_id": browser.uuidString.lowercased()], socket)
                case "input-ready" where !submitted && row["pane_id"] as? String == pane && row["ready"] as? Bool != false:
                    guard let submission else { continue }
                    if case .stop = action, submission["text"] as? String == "\u{03}" {
                        let id = pane.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                        let data = try await tunnel.get("/api/pane/read?pane_id=\(id)&source=visible", seconds: 5)
                        let read = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                        guard let screen = (read?["read"] as? [String: Any])?["text"] as? String, canInterrupt(agent, screen: screen) else {
                            throw SshFailure("agent-not-ready", "No interrupt prompt is visible. Check the terminal.")
                        }
                        try await tunnel.reserveInterrupt(pane)
                    }
                    try Task.checkCancellation()
                    submitted = true
                    try await write(submission, socket)
                case "input-result" where submitted && row["id"] as? Int == inputID && row["pane_id"] as? String == pane:
                    guard case .stop = action, var next = submission else { continue }
                    guard row["ok"] as? Bool == true else { throw unconfirmed }
                    guard inputID == 1, ["devin", "kilo", "maki"].contains(agent) else { return .sent }
                    // One Escape only arms these agents. Never send the second on another connection.
                    try await Task.sleep(nanoseconds: 150_000_000)
                    inputID = 2
                    next["id"] = inputID
                    try await write(next, socket)
                case "submit-result" where submitted && row["id"] as? Int == 1 && row["pane_id"] as? String == pane:
                    guard case .text = action else { continue }
                    return try receipt(row, queued: submission?["delivery"] as? String == "queue")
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

    static func receipt(_ row: [String: Any], queued: Bool = false) throws -> Outcome {
        if row["ok"] as? Bool == true {
            let replay = row["replayed"] as? Bool == true
            if let value = row["pending"] {
                guard let pending = value as? [String: Any],
                      replay || pending["request_id"] == nil || pending["request_id"] as? Int == 1 else { throw unconfirmed }
                switch pending["state"] as? String {
                case "queued", "sending": return .queued
                case "held": return .held
                default: throw unconfirmed
                }
            }
            if replay || (queued && row["typed_now"] as? Bool != true) { return .accepted }
            return .sent
        }
        // submitNotTyped in packages/protocol/submit-outcome.ts. Never invite a retry after a possible paste.
        let refusedBeforeInput: Set = ["agent_blocked", "read_only", "submit_timeout", "agent_not_ready", "pending_input_unsupported",
            "invalid_delivery", "invalid_submit_text", "invalid_submit_id", "pending_limit", "pending_not_found", "pending_busy",
            "invalid_pending_action", "pending_target_changed", "first_message_launch_ended", "first_message_unverified",
            "pending_lease_lost", "not_attached", "input_not_ready", "attach_held", "pane_not_found", "retired_submit_id",
            "input_draft", "rewind_dialog_open", "held_input", "not_transmitted", "capabilities_unknown", "agent_only_unsupported",
            "session_target_unsupported", "pending_hold_unsupported"]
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
