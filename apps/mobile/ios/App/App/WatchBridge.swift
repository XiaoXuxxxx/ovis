import Foundation
import OSLog
import OvisSpeech
import OvisSshCore
import UIKit
import WatchConnectivity

@MainActor private final class WatchBackgroundJob {
    private var id: UIBackgroundTaskIdentifier = .invalid
    private var active = true
    var task: Task<Void, Never>?
    let permit = WatchWorkPermit()

    init(_ name: String, onExpiry: @escaping () -> Void = {}) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            guard let self else { return }
            self.permit.cancel()
            self.task?.cancel()
            self.finish(onExpiry)
        }
    }

    func finish(_ reply: () -> Void = {}) {
        guard active else { return }
        active = false
        task = nil
        reply()
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}

private final class WatchWorkPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func cancel() { lock.withLock { active = false } }
    func allowsWork() -> Bool { lock.withLock { active } }
}

/// The watch app's way to the PCs (App/OvisWatch): the watch asks over WatchConnectivity, this phone reads each SSH PC's
/// Ovis and answers with JSON the watch shows as it is. It reads, sends the watch's replies and stop, and decodes the watch's
/// dictation with the app's own speech models. Runs from a background launch too (the watch's
/// sendMessage wakes this app): it needs no WebView and never waits on the main queue.
///
///   ["ask": "list"]                         -> ["json": WatchList]  every PC's workspaces, tabs and panes with their status
///   ["ask": "pane", "pc": id, "pane": id]   -> ["json": WatchPane]  the agent's last words, or a shell's screen
///   while the watch keeps asking for the list, ["push": WatchList] is sent to it whenever the list changes
///   ["ask": "send", "pc": id, "pane": id, "agent": name, "scope": binding, "action": "text", "command": uuid, "text": words] -> composer receipt
///   ["ask": "send", ..., "action": "stop"]  -> ["json": {ok}]  the agent's stop key
///   ["ask": "answer", "pc": id, "pane": id, "prompt": id, "option": n | "text": words] -> ["json": {ok}]  the card's pick
///   ["ask": "models"]                       -> ["json": {models [{id, name, badge}], last}]  the speech models here
///   ["ask": "audio", "take": id, "seq": n, "chunk": Data] -> ["json": {ok}]  a piece of a recording (a message is capped)
///   ["ask": "transcribe", "take": id, "count": n, "model": id] -> ["json": {text}]  the recording's words
///   any failure                             -> ["error": words]
final class WatchBridge: NSObject, WCSessionDelegate {
    static let shared = WatchBridge()
    fileprivate static let log = Logger(subsystem: "ovis.watch", category: "bridge")
    private static let tunnels = Tunnels()
    private static let live = Live()
    private static let takes = Takes()
    private static let receipt: UUID = {
        let key = "OvisWatch.receipt"
        if let saved = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) { return saved }
        let made = UUID()
        UserDefaults.standard.set(made.uuidString, forKey: key)
        return made
    }()

    /// Retain a few short recordings, not every interrupted transfer until the phone app exits.
    actor Takes {
        private struct Recording {
            let token = UUID()
            var chunks: [Int: Data] = [:]
        }
        private var pieces: [String: Recording] = [:]

        func add(_ take: String, _ seq: Int, _ chunk: Data) throws {
            guard UUID(uuidString: take) != nil, (0..<8).contains(seq), (1...40_000).contains(chunk.count) else {
                throw SshFailure("internal", "Invalid recording chunk")
            }
            if pieces[take] == nil {
                guard pieces.count < 4 else { throw SshFailure("internal", "Too many unfinished recordings. Try again shortly.") }
                let recording = Recording()
                pieces[take] = recording
                Task {
                    do { try await Task.sleep(nanoseconds: 45_000_000_000) } catch { return }
                    if pieces[take]?.token == recording.token { discard(take) }
                }
            }
            pieces[take]?.chunks[seq] = chunk
        }

        func discard(_ take: String) { pieces[take] = nil }

        func take(_ take: String, count: Int) -> Data? {
            guard let parts = pieces.removeValue(forKey: take)?.chunks, (1...8).contains(count), parts.count == count else { return nil }
            var audio = Data()
            for seq in 0..<count {
                guard let chunk = parts[seq] else { return nil }
                audio.append(chunk)
            }
            return audio
        }
    }

    private static func transcribe(take: String, count: Int, model: String, permit: WatchWorkPermit) async throws -> String {
        guard let audio = await takes.take(take, count: count) else { throw SshFailure("internal", "Part of the recording got lost. Try again.") }
        try Task.checkCancellation()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: file) }
        try audio.write(to: file)
        return try await withCheckedThrowingContinuation { done in
            OvisSpeech.shared.transcribeFile(file, model: model, shouldContinue: { permit.allowsWork() }) { text, error in
                if let text { return done.resume(returning: text) }
                done.resume(throwing: SshFailure("internal", [
                    "no-model": "No speech model in this app.", "no-speech": "Heard nothing. Try again closer.",
                    "audio": "Couldn't read the recording.", "cancelled": "The recording was cancelled."
                ][error ?? ""] ?? "The speech model failed."))
            }
        }
    }

    /// While the watch app is open (it asks for the list every 3 s), the list is read every second and sent to the watch
    /// as soon as it differs from the last one sent: a change shows there at once instead of at the watch's next ask.
    /// It stops 8 s after the watch's last ask, as the watch's screen went dark.
    actor Live {
        private var asked = Date.distantPast
        private var running = false
        private var reading: Task<Data, Error>?

        func read() async throws -> Data {
            if let reading { return try await reading.value }
            let progressive = !running
            let task = Task {
                try JSONSerialization.data(withJSONObject: await WatchBridge.list(progressive: progressive), options: .sortedKeys)
            }
            reading = task
            defer { reading = nil }
            return try await task.value
        }

        func touch(initial: Data) {
            asked = Date()
            guard !running else { return }
            running = true
            Task { await run(sent: initial) }
        }

        private func run(sent initial: Data) async {
            let job = await WatchBackgroundJob("watch-live")
            let permit = job.permit
            var sent = initial
            while permit.allowsWork() && Date().timeIntervalSince(asked) < 8 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard permit.allowsWork(), Date().timeIntervalSince(asked) < 8 else { break }
                if let data = try? await read(), data != sent, permit.allowsWork(), WCSession.default.isReachable {
                    sent = data
                    WCSession.default.sendMessage(["push": data], replyHandler: nil, errorHandler: nil)
                }
            }
            running = false
            await job.finish()
        }
    }

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Self.log.info("activated \(state.rawValue) \(String(describing: error), privacy: .public)")
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message["ask"] as? String == "discard-audio", let take = message["take"] as? String else { return }
        Task { await Self.takes.discard(take) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        Task { @MainActor in
            let ask = message["ask"] as? String
            let job = WatchBackgroundJob("watch") {
                replyHandler(["error": ask == "send"
                    ? "Delivery was not confirmed. Check the conversation before sending again."
                    : "The iPhone ran out of background time. Open Ovis there and try again.",
                              "code": ask == "send" ? "submit-unconfirmed" : "timeout"])
            }
            let permit = job.permit
            job.task = Task.detached {
                let started = Date()
                let reply: [String: Any]
                do { reply = ["json": try await Self.answer(message, permit: permit)] }
                catch { reply = ["error": Self.words(error), "code": (error as? SshFailure)?.kind ?? "internal"] }
                Self.log.info("\(ask ?? "?", privacy: .public) in \(Date().timeIntervalSince(started), privacy: .public)s")
                await job.finish { replyHandler(reply) }
            }
        }
    }

    private static func answer(_ message: [String: Any], permit: WatchWorkPermit) async throws -> Data {
        let pc = message["pc"] as? String ?? "", pane = message["pane"] as? String ?? ""
        let value: Any
        switch message["ask"] as? String {
        case "list":
            let data = try await live.read()
            try Task.checkCancellation()
            await live.touch(initial: data)
            return data
        case "pane":
            value = try await self.pane(pc: pc, pane: pane, asking: message["asking"] as? Bool ?? false)
        case "answer":
            value = try await answer(pc: pc, pane: pane, prompt: message["prompt"] as? String ?? "",
                                     option: message["option"] as? Int, text: message["text"] as? String)
        case "send":
            value = try await send(pc: pc, pane: pane, agent: message["agent"] as? String ?? "", scope: message["scope"] as? String ?? "",
                                   action: message["action"] as? String ?? "", text: message["text"] as? String ?? "",
                                   command: (message["command"] as? String).flatMap(UUID.init(uuidString:)))
        case "models":
            value = ["models": OvisSpeech.shared.localModels(), "last": OvisSpeech.shared.lastModel ?? ""]
        case "audio":
            try await takes.add(message["take"] as? String ?? "", message["seq"] as? Int ?? -1, message["chunk"] as? Data ?? Data())
            value = ["ok": true]
        case "transcribe":
            value = ["text": try await transcribe(take: message["take"] as? String ?? "", count: message["count"] as? Int ?? 0,
                                                  model: message["model"] as? String ?? "", permit: permit)]
        default: throw SshFailure("internal", "Unknown ask")
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    // MARK: PCs

    /// A PC the watch can read: the app's own SSH PCs.
    struct Target {
        let id: String
        let name: String
        let open: @Sendable () async throws -> SshConnection
    }

    static func targets() -> [Target] {
        let store = OvisSsh.store
        let pcs = store.list()
        let hosts = Dictionary(grouping: pcs, by: { $0.host.lowercased() })
        return pcs.map { pc in
            let name = hosts[pc.host.lowercased()]?.count == 1 ? pc.host : pc.label
            return Target(id: pc.origin, name: name) {
                let check = SshConnection.HostKeyCheck(expectedAlgorithm: pc.hostKeyAlgorithm, expectedKey: pc.hostKey)
                if pc.auth == "tailscale" {
                    return try await SshConnection.openTailscale(host: pc.host, port: pc.port, check: check, user: pc.user, waitSeconds: 0) {
                        SshConnection.checkLink($0) == nil ? nil : SshFailure("tailscale-check", "Tailscale asks to approve this phone: open Ovis on the iPhone")
                    }
                }
                return try await SshConnection.open(host: pc.host, port: pc.port, check: check, user: pc.user, key: try store.signInKey(pc))
            }
        }
    }

    /// Reuse recent connections; a socket the phone may have lost in the background is opened again.
    actor Tunnels {
        private var open: [String: (tunnel: SshTunnel, used: Date)] = [:]

        func tunnel(_ target: Target) async -> SshTunnel {
            if let kept = open[target.id], Date().timeIntervalSince(kept.used) < 20 {
                open[target.id] = (kept.tunnel, Date())
                return kept.tunnel
            }
            let stale = open[target.id]
            let made = SshTunnel(gate: UUID().uuidString, port: 0, dialer: {
                SshConnectionLink(try await target.open(), port: 7317)
            }, listener: { _ in })
            open[target.id] = (made, Date())
            if let stale { await stale.tunnel.close() }
            return made
        }

        func drop(_ id: String, ifCurrent tunnel: SshTunnel) async {
            guard open[id]?.tunnel === tunnel else { return }
            open.removeValue(forKey: id)
            await tunnel.close()
        }
    }

    static func get(_ target: Target, _ path: String, seconds: UInt64 = 10) async throws -> [String: Any] {
        let tunnel = await tunnels.tunnel(target)
        let body: Data
        do {
            body = try await tunnel.get(path, seconds: seconds)
        } catch {
            if !Task.isCancelled { await tunnels.drop(target.id, ifCurrent: tunnel) }
            throw error
        }
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw SshFailure("internal", "Not JSON") }
        return json
    }

    static func query(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }

    static func words(_ error: Error) -> String {
        (error as? SshFailure)?.message ?? error.localizedDescription
    }

    // MARK: list

    /// WatchList, every PC's herdr session as the watch draws it:
    ///   `pcs` [{id, name, error?}]
    ///   `workspaces` [{pc, id, label, status}] and `tabs` [{pc, id, workspace, label, status}] in herdr's order
    ///   `panes` [{pc, pc_name, pane, workspace_id, tab_id, agent?, status, workspace?, tab?, title?}], a bare shell too
    ///   (no `agent`)
    static func list(progressive: Bool = false) async -> [String: Any] {
        let targets = targets()
        let read = await withTaskGroup(of: (Int, [String: Any]).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask {
                    do {
                        var one = try await session(target)
                        one["pc"] = ["id": target.id, "name": target.name]
                        return (index, one)
                    } catch {
                        log.error("\(target.name, privacy: .public): \(String(describing: error), privacy: .public)")
                        return (index, ["pc": ["id": target.id, "name": target.name, "error": words(error)]])
                    }
                }
            }
            var all = [(Int, [String: Any])]()
            for await one in group {
                all.append(one)
                if progressive, all.count < targets.count, one.1["panes"] != nil, WCSession.default.isReachable,
                   let data = try? JSONSerialization.data(withJSONObject: roster([one.1])) {
                    WCSession.default.sendMessage(["partial": data], replyHandler: nil, errorHandler: nil)
                }
            }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return roster(read)
    }

    private static func roster(_ pcs: [[String: Any]]) -> [String: Any] {
        func all(_ key: String) -> [[String: Any]] { pcs.flatMap { $0[key] as? [[String: Any]] ?? [] } }
        return ["pcs": pcs.compactMap { $0["pc"] }, "workspaces": all("workspaces"), "tabs": all("tabs"), "panes": all("panes")]
    }

    static func session(_ target: Target) async throws -> [String: Any] {
        let snapshot = try await get(target, "/api/session?passive=1")["snapshot"] as? [String: Any] ?? [:]
        let pcName = target.name
        let workspaces: [[String: Any]] = (snapshot["workspaces"] as? [[String: Any]] ?? []).compactMap { space in
            guard let id = space["workspace_id"] as? String else { return nil }
            return ["pc": target.id, "id": id, "label": space["label"] as? String ?? "Workspace",
                    "status": space["agent_status"] as? String ?? "unknown"]
        }
        let tabs: [[String: Any]] = (snapshot["tabs"] as? [[String: Any]] ?? [])
            .sorted { ($0["number"] as? Int ?? 0) < ($1["number"] as? Int ?? 0) }
            .compactMap { tab in
                guard let id = tab["tab_id"] as? String, let space = tab["workspace_id"] as? String else { return nil }
                let label = tab["label"] as? String ?? ""
                // herdr names a tab by its number until someone names it
                return ["pc": target.id, "id": id, "workspace": space, "label": Int(label) == nil && !label.isEmpty ? label : "Tab " + label,
                        "status": tab["agent_status"] as? String ?? "unknown"]
            }
        let spaceNames = Dictionary(workspaces.map { ($0["id"] as! String, $0["label"] as! String) }, uniquingKeysWith: { a, _ in a })
        let tabNames = Dictionary(tabs.map { ($0["id"] as! String, $0["label"] as! String) }, uniquingKeysWith: { a, _ in a })
        let panes = (snapshot["panes"] as? [[String: Any]] ?? []).filter { $0["pane_id"] is String }
        let rows: [[String: Any]] = panes.map { pane in
            let id = pane["pane_id"] as? String ?? ""
            var row: [String: Any] = ["pc": target.id, "pc_name": pcName, "pane": id,
                                      "workspace_id": pane["workspace_id"] as? String ?? "", "tab_id": pane["tab_id"] as? String ?? "",
                                      "status": pane["agent_status"] as? String ?? "unknown"]
            row["agent"] = pane["agent"] as? String
            row["scope"] = SshAgentReply.scope(pane: pane, lifetime: snapshot["herdr_lifetime"] as? String)
            row["workspace"] = (pane["workspace_id"] as? String).flatMap { spaceNames[$0] }
            row["tab"] = (pane["tab_id"] as? String).flatMap { tabNames[$0] }
            row["title"] = (pane["label"] as? String) ?? (pane["title"] as? String)
            return row
        }
        return ["workspaces": workspaces, "tabs": tabs, "panes": rows]
    }

    // MARK: pane

    /// WatchPane: `turns` [{role, at, parts [{kind: text|tool|thinking, text, aside?, state?}]}], the last two exchanges
    /// as the watch's chat draws them; or `screen` (the terminal's last lines) when there is no conversation to read, a
    /// bare shell's for one.
    static func pane(pc: String, pane: String, asking: Bool) async throws -> [String: Any] {
        let target = try target(pc)
        let id = query(pane)
        // prompts=2: the last two exchanges only (a whole conversation can be far past what one message may carry)
        let read = (try? await get(target, "/api/pane/conversation?pane_id=\(id)&prompts=2"))?["turns"] as? [[String: Any]] ?? []
        let turns = read.suffix(10).compactMap(chatTurn)
        // the card a waiting agent shows (permission, question, plan), read only while it waits: plan=0 asks for no plan file
        let card = asking ? (try? await get(target, "/api/pane/prompt?pane_id=\(id)&plan=0"))?["prompt"] as? [String: Any] : nil
        let prompt = card.map(watchPrompt)
        var answer: [String: Any] = [:]
        if let prompt { answer["prompt"] = prompt }
        if !turns.isEmpty {
            answer["turns"] = turns
        } else if let read = try? await get(target, "/api/pane/read?pane_id=\(id)&lines=15&source=visible"),
                  let text = (read["read"] as? [String: Any])?["text"] as? String {
            answer["screen"] = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(15).joined(separator: "\n")
        }
        return answer
    }

    /// An InteractivePrompt (packages/protocol/pane-prompt.ts) cut to what the watch answers: one pick, or typed words
    /// where the card takes them. A card of several picks or several steps is shown, but answered in Ovis.
    static func watchPrompt(_ card: [String: Any]) -> [String: Any] {
        let options = (card["options"] as? [[String: Any]] ?? []).map { option in
            ["label": option["label"] as? String ?? "", "detail": clip(option["description"] as? String ?? "", 160),
             "recommended": option["recommended"] as? Bool ?? false] as [String: Any]
        }
        let steps = (card["steps"] as? [Any])?.count ?? 0
        return [
            "id": card["id"] as? String ?? "", "kind": card["kind"] as? String ?? "question",
            "title": card["title"] as? String ?? "", "question": clip(card["question"] as? String ?? "", 400),
            "body": clip(card["body"] as? String ?? "", 600), "options": options,
            "custom": card["custom_option_index"] as? Int ?? -1,
            "here": card["multi_select"] as? Bool != true && steps < 2,
        ]
    }

    /// Answers the card the watch showed; Ovis refuses it (409) if the card changed since.
    static func answer(pc: String, pane: String, prompt: String, option: Int?, text: String?) async throws -> [String: Any] {
        var body: [String: Any] = ["pane_id": pane, "prompt_id": prompt]
        if let option { body["option_index"] = option }
        if let text { body["custom_text"] = text }
        do {
            try await post(try target(pc), "/api/pane/prompt/answer", body)
        } catch let failure as SshFailure where failure.message.contains("409") {
            throw SshFailure("internal", "It changed on the screen. Look again.")
        }
        return ["ok": true]
    }

    /// One turn for the watch, every part kind the web's chat draws (packages/protocol/conversation.ts), cut to what a
    /// watch shows: text {text, aside, failed}, thinking {text}, tool {name, text, state}, skill {text}, image,
    /// compact, notice {text, source}, shell {text, output}, tasks {count, failed}, wait {count}.
    static func chatTurn(_ turn: [String: Any]) -> [String: Any]? {
        var parts: [[String: Any]] = []
        for part in turn["parts"] as? [[String: Any]] ?? [] {
            let text = part["text"] as? String ?? ""
            switch part["kind"] as? String {
            case "text":
                guard !text.isEmpty else { continue }
                parts.append(["kind": "text", "text": clip(text, 1200), "aside": part["phase"] as? String == "commentary",
                              "failed": part["failed"] as? Bool == true])
            case "thinking":
                // its words as written, the end of them (the latest thought) when long
                guard !text.isEmpty else { continue }
                parts.append(["kind": "thinking", "text": String(text.suffix(600))])
            case "tool":
                let name = part["name"] as? String ?? "tool"
                let summary = (part["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ""
                let state = part["error"] as? Bool == true ? "error" : part["state"] as? String ?? "ok"
                parts.append(["kind": "tool", "name": name, "text": clip(summary, 90), "state": state])
            case "skill":
                parts.append(["kind": "skill", "text": (part["skill"] as? [String: Any])?["name"] as? String ?? "skill"])
            case "image":
                parts.append(["kind": "image", "text": ""])
            case "compact":
                parts.append(["kind": "compact", "text": ""])
            case "notice":
                parts.append(["kind": "notice", "text": clip(text, 200), "source": part["source"] as? String ?? ""])
            case "shell":
                let output = [part["stdout"], part["stderr"]].compactMap { $0 as? String }.joined(separator: "\n")
                parts.append(["kind": "shell", "text": clip(part["command"] as? String ?? "", 200),
                              "output": String(output.suffix(300))])
            case "task_result":
                let tasks = part["tasks"] as? [[String: Any]] ?? []
                parts.append(["kind": "tasks", "text": "", "count": tasks.count,
                              "bad": tasks.filter { $0["status"] as? String == "failed" }.count])
            case "goal_wait":
                let waiting = (part["waiting_on"] as? [String: Any] ?? [:]).values.compactMap { $0 as? Int }.reduce(0, +)
                parts.append(["kind": "wait", "text": "", "count": waiting])
            default:
                continue
            }
        }
        guard !parts.isEmpty else { return nil }
        return ["role": turn["role"] as? String ?? "assistant", "at": turn["ts"] as? String ?? "",
                "end": turn["end_ts"] as? String ?? "", "parts": Array(parts.suffix(24))]
    }

    /// Replies go through the host composer. Stop still uses the agent's key after checking the displayed session.
    static func send(pc: String, pane: String, agent: String, scope: String, action: String, text: String, command: UUID?) async throws -> [String: Any] {
        let target = try target(pc)
        guard !scope.isEmpty, !agent.isEmpty else { throw SshFailure("target-changed", "Can't verify this agent session. Use Ovis on the iPhone.") }
        switch action {
        case "text":
            guard let command else { throw SshFailure("invalid-submit", "Reopen Ovis on the Watch before sending.") }
            try await SshAgentReply.send(on: tunnels.tunnel(target), pane: pane, agent: agent, scope: scope,
                                         words: text, command: command, browser: receipt)
        case "stop":
            let snapshot = try await get(target, "/api/session?passive=1")["snapshot"] as? [String: Any]
            let current = (snapshot?["panes"] as? [[String: Any]])?.first { $0["pane_id"] as? String == pane }
            guard let current, current["agent"] as? String == agent,
                  SshAgentReply.scope(pane: current, lifetime: snapshot?["herdr_lifetime"] as? String) == scope else {
                throw SshFailure("target-changed", "The agent session changed. Reopen the pane before stopping it.")
            }
            // the web Stop's keys (apps/web/src/lib/hermesStop.ts stopKey): Ctrl+C for hermes and grok, Esc twice
            // for the agents whose first Esc only arms it, else one Esc
            // shortcut: hermes/grok skip the web's "is there a turn to cancel" screen check, a second Ctrl+C may quit them
            switch agent {
            case "hermes", "grok":
                try await post(target, "/api/pane/keys", ["pane_id": pane, "keys": ["ctrl+c"]])
            case "devin", "kilo", "maki":
                try await post(target, "/api/pane/keys", ["pane_id": pane, "keys": ["esc"]])
                try await Task.sleep(nanoseconds: 150_000_000)
                try await post(target, "/api/pane/keys", ["pane_id": pane, "keys": ["esc"]])
            default:
                try await post(target, "/api/pane/keys", ["pane_id": pane, "keys": ["esc"]])
            }
        default:
            throw SshFailure("internal", "Unknown action")
        }
        return ["ok": true]
    }

    static func target(_ pc: String) throws -> Target {
        guard let target = targets().first(where: { $0.id == pc }) else { throw SshFailure("internal", "That PC is no longer in the app") }
        return target
    }

    static func post(_ target: Target, _ path: String, _ body: [String: Any]) async throws {
        let json = try JSONSerialization.data(withJSONObject: body)
        let tunnel = await tunnels.tunnel(target)
        try Task.checkCancellation()
        _ = try await tunnel.post(path, json: json, seconds: 10)
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}
