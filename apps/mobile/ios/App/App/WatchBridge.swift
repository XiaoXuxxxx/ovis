import Foundation
import OSLog
import OvisSpeech
import OvisSshCore
import UIKit
import WatchConnectivity

/// The watch app's way to the PCs (App/OvisWatch): the watch asks over WatchConnectivity, this phone reads each SSH PC's
/// Ovis and answers with JSON the watch shows as it is. It reads, sends the watch's replies and stop, and decodes the watch's
/// dictation with the app's own speech models. Runs from a background launch too (the watch's
/// sendMessage wakes this app): it needs no WebView and never waits on the main queue.
///
///   ["ask": "list"]                         -> ["json": WatchList]  every PC's workspaces, tabs and panes with their status
///   ["ask": "pane", "pc": id, "pane": id]   -> ["json": WatchPane]  the agent's last words, or a shell's screen
///   while the watch keeps asking for the list, ["push": WatchList] is sent to it whenever the list changes
///   ["ask": "send", "pc": id, "pane": id, "agent": name, "action": "text", "text": words] -> ["json": {ok}]  typed, then Enter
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

    /// The watch's recordings, as their pieces arrive.
    actor Takes {
        private var pieces: [String: [Int: Data]] = [:]

        func add(_ take: String, _ seq: Int, _ chunk: Data) {
            if pieces.count > 4 { pieces.removeAll() }  // takes the watch gave up on
            pieces[take, default: [:]][seq] = chunk
        }

        func take(_ take: String, count: Int) -> Data? {
            defer { pieces[take] = nil }
            guard let parts = pieces[take], parts.count == count else { return nil }
            return (0..<count).reduce(into: Data()) { all, seq in all.append(parts[seq] ?? Data()) }
        }
    }

    static func transcribe(take: String, count: Int, model: String) async throws -> String {
        guard let audio = await takes.take(take, count: count) else { throw SshFailure("internal", "Part of the recording got lost. Try again.") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString).m4a")
        try audio.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await withCheckedThrowingContinuation { done in
            OvisSpeech.shared.transcribeFile(file, model: model) { text, error in
                if let text { return done.resume(returning: text) }
                done.resume(throwing: SshFailure("internal", [
                    "no-model": "No speech model in this app.", "no-speech": "Heard nothing. Try again closer.",
                    "audio": "Couldn't read the recording.",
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

        func touch() {
            asked = Date()
            guard !running else { return }
            running = true
            Task.detached { await self.run() }
        }

        private func quiet() -> Bool { Date().timeIntervalSince(asked) > 8 }

        private func run() async {
            let task = await MainActor.run { UIApplication.shared.beginBackgroundTask(withName: "watch-live") }
            var sent: Data?
            while !quiet() {
                // sorted keys, so the same list makes the same bytes and only a change is sent
                if let data = try? JSONSerialization.data(withJSONObject: await WatchBridge.list(), options: .sortedKeys), data != sent,
                   WCSession.default.isReachable {
                    sent = data
                    WCSession.default.sendMessage(["push": data], replyHandler: nil, errorHandler: nil)
                    WatchBridge.log.info("pushed a changed list")
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            running = false
            await MainActor.run { UIApplication.shared.endBackgroundTask(task) }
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

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch")
        Task.detached {
            let started = Date()
            let reply: [String: Any]
            do {
                let answer: Any
                switch message["ask"] as? String {
                case "list":
                    await Self.live.touch()
                    answer = await Self.list()
                case "pane":
                    answer = try await Self.pane(pc: message["pc"] as? String ?? "", pane: message["pane"] as? String ?? "",
                                                 asking: message["asking"] as? Bool ?? false)
                case "answer":
                    answer = try await Self.answer(pc: message["pc"] as? String ?? "", pane: message["pane"] as? String ?? "",
                                                   prompt: message["prompt"] as? String ?? "", option: message["option"] as? Int,
                                                   text: message["text"] as? String)
                case "send":
                    answer = try await Self.send(pc: message["pc"] as? String ?? "", pane: message["pane"] as? String ?? "",
                                                 agent: message["agent"] as? String ?? "",
                                                 action: message["action"] as? String ?? "", text: message["text"] as? String ?? "")
                case "models":
                    answer = ["models": OvisSpeech.shared.localModels(), "last": OvisSpeech.shared.lastModel ?? ""]
                case "audio":
                    await Self.takes.add(message["take"] as? String ?? "", message["seq"] as? Int ?? 0, message["chunk"] as? Data ?? Data())
                    answer = ["ok": true]
                case "transcribe":
                    answer = ["text": try await Self.transcribe(take: message["take"] as? String ?? "", count: message["count"] as? Int ?? 0,
                                                                model: message["model"] as? String ?? "")]
                default: throw SshFailure("internal", "Unknown ask")
                }
                reply = ["json": try JSONSerialization.data(withJSONObject: answer)]
            } catch {
                reply = ["error": Self.words(error)]
            }
            Self.log.info("\(message["ask"] as? String ?? "?", privacy: .public) in \(Date().timeIntervalSince(started), privacy: .public)s")
            replyHandler(reply)
            // after the reply, so a main queue that stalls in a background launch delays nothing the watch waits on
            await MainActor.run { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    // MARK: PCs

    /// A PC the watch can read: the app's own SSH PCs, and in a Debug build those of debug-pcs.json it lacks.
    struct Target {
        let id: String
        let name: String
        let host: String
        let open: @Sendable () async throws -> SshConnection
    }

    static func targets() -> [Target] {
        let store = OvisSsh.store
        var list = store.list().map { pc in
            Target(id: pc.origin, name: pc.host, host: pc.host) {
                let check = SshConnection.HostKeyCheck(expectedAlgorithm: pc.hostKeyAlgorithm, expectedKey: pc.hostKey)
                if pc.auth == "tailscale" {
                    return try await SshConnection.openTailscale(host: pc.host, port: pc.port, check: check, user: pc.user, waitSeconds: 0) {
                        SshConnection.checkLink($0) == nil ? nil : SshFailure("tailscale-check", "Tailscale asks to approve this phone: open Ovis on the iPhone")
                    }
                }
                return try await SshConnection.open(host: pc.host, port: pc.port, check: check, user: pc.user, key: try store.signInKey(pc))
            }
        }
        #if DEBUG
        for pc in debugPcs() where !list.contains(where: { $0.host == pc.host }) {
            list.append(Target(id: "debug:" + pc.host, name: pc.name, host: pc.host) {
                let check = SshConnection.HostKeyCheck(expectedAlgorithm: "ssh-ed25519", expectedKey: pc.hostKey)
                return try await SshConnection.open(host: pc.host, port: pc.port ?? 22, check: check, user: pc.user, key: try SshKeys.read(pc.key, passphrase: "").key)
            })
        }
        #endif
        return list
    }

    /// shortcut: Debug builds carry debug-pcs.json (the Mac's key and the PCs' host keys, never committed), so a fresh
    /// install reaches the test PCs at once; it goes when testing no longer needs it.
    struct DebugPc: Decodable {
        let name: String
        let host: String
        let port: Int?
        let user: String
        /// the PC's ed25519 host key, Base64 as in known_hosts
        let hostKey: String
        /// an OpenSSH private key without a passphrase
        let key: String
    }

    static func debugPcs() -> [DebugPc] {
        guard let url = Bundle.main.url(forResource: "debug-pcs", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([DebugPc].self, from: data)) ?? []
    }

    /// One SSH tunnel per PC, kept while the watch keeps asking (it asks every 15 s while open): one quiet for longer is
    /// made again, as iOS may have ended its socket while this app slept.
    actor Tunnels {
        private var open: [String: (tunnel: SshTunnel, used: Date)] = [:]
        /// each PC's own name, asked once over its first connection (the app keeps only its address)
        private var names: [String: String] = [:]

        func name(_ id: String) -> String? { names[id] }

        func named(_ id: String, _ name: String) { names[id] = name }

        func tunnel(_ target: Target) async -> SshTunnel {
            if let kept = open[target.id], Date().timeIntervalSince(kept.used) < 20 {
                open[target.id] = (kept.tunnel, Date())
                return kept.tunnel
            }
            if let stale = open[target.id] { await stale.tunnel.close() }
            let made = SshTunnel(gate: "", port: 0, dialer: {
                let connection = try await target.open()
                if await self.name(target.id) == nil,
                   let name = try? await connection.run("hostname", timeout: 5).trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    await self.named(target.id, name)
                }
                return SshConnectionLink(connection, port: 7317)
            }, listener: { _ in })
            open[target.id] = (made, Date())
            return made
        }

        func drop(_ id: String) async {
            await open.removeValue(forKey: id)?.tunnel.close()
        }
    }

    static func get(_ target: Target, _ path: String, seconds: UInt64 = 10) async throws -> [String: Any] {
        let body: Data
        do {
            body = try await tunnels.tunnel(target).get(path, seconds: seconds)
        } catch {
            await tunnels.drop(target.id)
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
    static func list() async -> [String: Any] {
        let targets = targets()
        let read = await withTaskGroup(of: (Int, [String: Any]).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask {
                    do {
                        var one = try await session(target)
                        one["pc"] = ["id": target.id, "name": await tunnels.name(target.id) ?? target.name]
                        return (index, one)
                    } catch {
                        log.error("\(target.name, privacy: .public): \(String(describing: error), privacy: .public)")
                        return (index, ["pc": ["id": target.id, "name": target.name, "error": words(error)]])
                    }
                }
            }
            var all = [(Int, [String: Any])]()
            for await one in group { all.append(one) }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        func all(_ key: String) -> [[String: Any]] { read.flatMap { $0[key] as? [[String: Any]] ?? [] } }
        return ["pcs": read.compactMap { $0["pc"] }, "workspaces": all("workspaces"), "tabs": all("tabs"), "panes": all("panes")]
    }

    static func session(_ target: Target) async throws -> [String: Any] {
        let snapshot = try await get(target, "/api/session")["snapshot"] as? [String: Any] ?? [:]
        let pcName = await tunnels.name(target.id) ?? target.name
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

    /// `text`: types the words and presses Enter, as a person at the terminal would; `stop`: the key the
    /// web's Stop sends that agent (shown only while it works: on Claude's idle box Esc opens rewind).
    static func send(pc: String, pane: String, agent: String, action: String, text: String) async throws -> [String: Any] {
        let target = try target(pc)
        switch action {
        case "text":
            guard !text.isEmpty else { throw SshFailure("internal", "Nothing to send") }
            try await post(target, "/api/pane/input", ["pane_id": pane, "text": text])
            try await post(target, "/api/pane/keys", ["pane_id": pane, "keys": ["enter"]])
        case "stop":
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
        do {
            _ = try await tunnels.tunnel(target).post(path, json: json, seconds: 10)
        } catch {
            await tunnels.drop(target.id)
            throw error
        }
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}
