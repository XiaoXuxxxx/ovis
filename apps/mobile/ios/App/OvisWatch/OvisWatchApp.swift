import AVFoundation
import Combine
import SwiftUI
import WatchConnectivity
import WatchKit

/// Ovis on the watch: a raised wrist answers "does anything need me?" first. Home leads with that answer, lists only
/// agents with something going on (needing you, working, finished), folds the idle ones into one row, and ends with the
/// computers to browse (PC > workspace > tab > pane). An agent's page is its chat as the web draws it, with Stop in the
/// left corner while it works and Reply in the right: your quick replies, typing, or speech the iPhone's model writes down. The watch holds no key: the iPhone app answers (App/WatchBridge.swift), woken in the background
/// when it is not running, and is asked again every few seconds while the screen is on.
///
/// Launch arguments, for the simulator: `-demo` shows made-up PCs instead of asking the iPhone; `-route idle`,
/// `-route pc:<id>`, `-route pane:<pane id>` opens that page.
@main
struct OvisWatchApp: App {
    @StateObject private var phone = Phone()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Root()
                .environmentObject(phone)
                // asks while the screen is on; a lowered wrist ends the loop
                .task(id: phase == .active) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        await phone.refresh()
                        try? await Task.sleep(for: .seconds(3))
                    }
                }
        }
    }
}

enum Route: Hashable {
    case idle
    case pc(String)
    case space(Space)
    case tab(Tab)
    case pane(Pane)

    var computer: String? {
        switch self {
        case .idle: nil
        case .pc(let id): id
        case .space(let space): space.pc
        case .tab(let tab): tab.pc
        case .pane(let pane): pane.pc
        }
    }
}

struct Root: View {
    @EnvironmentObject private var phone: Phone
    @State private var path: [Route] = []
    @State private var pickingComputer = false

    var body: some View {
        NavigationStack(path: $path) {
            Home()
                .navigationDestination(for: Route.self) { route in
                    Group {
                        switch route {
                        case .idle: IdleList()
                        case .pc(let id): PcView(id: id)
                        case .space(let space): TabList(space: space)
                        case .tab(let tab): PaneList(tab: tab)
                        case .pane(let pane): PaneDetail(pane: pane)
                        }
                    }
                    .toolbar {
                        if let computer = route.computer {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { pickingComputer = true } label: { Image(systemName: "desktopcomputer") }
                                    .accessibilityLabel("Switch computer")
                                    .accessibilityValue(phone.pcs.first { $0.id == computer }?.name ?? "")
                            }
                        }
                    }
                }
        }
        .sheet(isPresented: $pickingComputer) {
            ComputerPicker(current: path.last?.computer, pick: pickComputer)
        }
        .onAppear {
            path = Demo.route(phone)
            if phone.demo { pickingComputer = Demo.computers }
        }
    }

    private func pickComputer(_ pc: Pc) {
        if pc.id != path.last?.computer {
            guard phone.pcs.contains(where: { $0.id == pc.id && $0.error == nil }) else { return }
            path = [.pc(pc.id)]
        }
        pickingComputer = false
    }
}

// MARK: what the iPhone answers (WatchBridge's WatchList and WatchPane)

struct Pc: Codable, Identifiable {
    let id: String
    let name: String
    let error: String?
}

struct Space: Codable, Hashable, Identifiable {
    let pc: String
    let id: String
    let label: String
    let status: String
}

struct Tab: Codable, Hashable, Identifiable {
    let pc: String
    let id: String
    let workspace: String
    let label: String
    let status: String
}

struct Pane: Codable, Hashable, Identifiable {
    let pc: String
    let pcName: String
    let pane: String
    let workspaceId: String
    let tabId: String
    let agent: String?
    let status: String
    let workspace: String?
    let tab: String?
    let title: String?
    var scope: String? = nil

    var id: String { pc + "/" + pane }

    enum CodingKeys: String, CodingKey {
        case pc, pane, agent, status, workspace, tab, title, scope
        case pcName = "pc_name", workspaceId = "workspace_id", tabId = "tab_id"
    }

    var name: String { workspace ?? title ?? pane }
    var working: Bool { status == "working" || status == "waiting" }
}

struct ListReply: Codable {
    let pcs: [Pc]
    let workspaces: [Space]
    let tabs: [Tab]
    let panes: [Pane]

    func merging(_ partial: ListReply) -> ListReply {
        let ids = Set(partial.pcs.map(\.id))
        return ListReply(pcs: pcs.filter { !ids.contains($0.id) } + partial.pcs,
                         workspaces: workspaces.filter { !ids.contains($0.pc) } + partial.workspaces,
                         tabs: tabs.filter { !ids.contains($0.pc) } + partial.tabs,
                         panes: panes.filter { !ids.contains($0.pc) } + partial.panes)
    }
}

struct SpeechModel: Codable, Hashable {
    let id: String
    let name: String
    let badge: String
}

struct SpeechModels: Codable {
    let models: [SpeechModel]
    let last: String
}

/// WatchBridge.pane: the last exchanges as chat turns, or a shell's screen.
struct PaneReply: Codable, Equatable {
    var turns: [Turn]?
    var screen: String?
    var prompt: Prompt?
}

/// WatchBridge.watchPrompt: the card a waiting agent shows (a permission, a question, a plan). `custom`: the option
/// that takes typed words, -1 for none; `here`: false for a card of several picks or steps, answered in Ovis.
struct Prompt: Codable, Equatable {
    let id: String
    let kind: String
    let title: String
    let question: String
    let body: String
    let options: [Option]
    let custom: Int
    let here: Bool

    struct Option: Codable, Equatable {
        let label: String
        let detail: String
        let recommended: Bool
    }
}

struct Turn: Codable, Equatable {
    let role: String
    let at: String
    var end: String?
    let parts: [Part]
}

/// WatchBridge.chatTurn's parts: text, thinking, tool, skill, image, compact, notice, shell, tasks, wait.
struct Part: Codable, Equatable {
    let kind: String
    let text: String
    var aside: Bool?
    var failed: Bool?
    var name: String?
    var state: String?
    var source: String?
    var output: String?
    var count: Int?
    var bad: Int?
}

// MARK: status, as the web app ranks it

enum Status {
    /// packages/protocol/attention.ts ROLLUP: what needs a look first
    static func rank(_ status: String) -> Int {
        ["blocked": 0, "failed": 1, "done": 2, "working": 3, "waiting": 4, "idle": 5][status] ?? 6
    }

    static func color(_ status: String) -> Color {
        switch status {
        case "blocked": return .orange
        case "failed": return .red
        case "working", "waiting": return .cyan
        case "done": return .green
        default: return .gray
        }
    }

    static func icon(_ status: String) -> String {
        switch status {
        case "blocked": return "hand.raised.fill"
        case "failed": return "exclamationmark"
        case "working": return "ellipsis"
        case "waiting": return "hourglass"
        case "done": return "checkmark"
        case "idle": return "moon.zzz.fill"
        default: return "questionmark"
        }
    }

    static func words(_ status: String) -> String {
        switch status {
        case "blocked": return "Needs you"
        case "failed": return "Failed"
        case "working": return "Working"
        case "waiting": return "Background work"
        case "done": return "Finished"
        case "idle": return "Idle"
        default: return "Unknown"
        }
    }

    /// Home's groups: what needs you, what runs, what finished; everything else is idle.
    static func group(_ status: String) -> Int {
        switch status {
        case "blocked", "failed": return 0
        case "working", "waiting": return 1
        case "done": return 2
        default: return 3
        }
    }
}

/// A status as a tinted disc with its symbol: the one mark every row and page uses.
struct Badge: View {
    let status: String
    var shell = false
    var size: CGFloat = 28

    var body: some View {
        let color = shell ? Color.gray : Status.color(status)
        ZStack {
            Circle().fill(color.opacity(0.25))
            Image(systemName: shell ? "terminal.fill" : Status.icon(status))
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(color)
                .symbolEffect(.variableColor.iterative, isActive: !shell && status == "working")
        }
        .frame(width: size, height: size)
        .accessibilityLabel(shell ? "Shell" : Status.words(status))
    }
}

/// "just now", "4m ago", "2h ago", "3d ago"
func ago(_ date: Date?, now: Date = Date()) -> String? {
    guard let date else { return nil }
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 { return "just now" }
    if seconds < 3600 { return "\(seconds / 60)m ago" }
    if seconds < 86400 { return "\(seconds / 3600)h ago" }
    return "\(seconds / 86400)d ago"
}

func parseDate(_ text: String?) -> Date? {
    guard let text else { return nil }
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return format.date(from: text) ?? ISO8601DateFormatter().date(from: text)
}

// MARK: the iPhone

final class Phone: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var reply: ListReply?
    @Published private(set) var updated: Date?
    @Published private(set) var failure: String?
    private var loading = false
    private var misses = 0
    let demo = ProcessInfo.processInfo.arguments.contains("-demo")

    private static let cacheKey = "list"

    struct Failure: LocalizedError {
        let errorDescription: String?
        var code: String? = nil

        static let unconfirmed = Failure(errorDescription: "Delivery was not confirmed. Go back and check the conversation before sending again.",
                                         code: "submit-unconfirmed")
    }

    private struct Cached: Codable {
        let reply: ListReply
        let at: Date
    }

    override init() {
        super.init()
        if demo {
            reply = Demo.list
            updated = Date()
            return
        }
        // The previous build reused this file and did not remove it.
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("reply.m4a"))
        // the last answer shows at once, its bar run out, while a new one is asked
        if let saved = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(Cached.self, from: saved) {
            reply = cached.reply
            updated = cached.at
        }
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    var pcs: [Pc] { reply?.pcs ?? [] }
    var panes: [Pane] { reply?.panes ?? [] }
    var agents: [Pane] {
        panes.filter { $0.agent != nil }.sorted { a, b in
            Status.rank(a.status) != Status.rank(b.status)
                ? Status.rank(a.status) < Status.rank(b.status) : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    func live(_ pane: Pane) -> Pane { panes.first { $0.id == pane.id } ?? pane }

    func ask(_ message: [String: Any]) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            WCSession.default.sendMessage(message, replyHandler: { answer in
                if let data = answer["json"] as? Data {
                    done.resume(returning: data)
                } else {
                    done.resume(throwing: Failure(errorDescription: answer["error"] as? String ?? "The iPhone gave no answer",
                                                  code: answer["code"] as? String))
                }
            }, errorHandler: { done.resume(throwing: $0) })
        }
    }

    @MainActor
    func refresh() async {
        if demo {
            updated = Date()
            return
        }
        guard !loading, WCSession.default.activationState == .activated else { return }
        loading = true
        defer { loading = false }
        do {
            apply(try JSONDecoder().decode(ListReply.self, from: try await ask(["ask": "list"])))
        } catch {
            // the iPhone is often not reachable for a moment right after the app opens: one miss shows nothing
            misses += 1
            if misses > 1 || reply == nil { failure = Self.words(error) }
        }
    }

    @MainActor
    private func apply(_ fresh: ListReply) {
        let waitingBefore = Set(panes.filter { $0.status == "blocked" }.map(\.id))
        let waitingNow = Set(fresh.panes.filter { $0.status == "blocked" }.map(\.id))
        if reply != nil && !waitingNow.subtracting(waitingBefore).isEmpty { WKInterfaceDevice.current().play(.notification) }
        withAnimation { reply = fresh }
        updated = Date()
        failure = nil
        misses = 0
        if let saved = try? JSONEncoder().encode(Cached(reply: fresh, at: Date())) {
            UserDefaults.standard.set(saved, forKey: Self.cacheKey)
        }
    }

    /// A fast PC can show during the first fetch without removing cached rows for those still connecting.
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let partial = message["partial"] as? Data
        guard let data = partial ?? (message["push"] as? Data),
              let fresh = try? JSONDecoder().decode(ListReply.self, from: data) else { return }
        Task { @MainActor in
            if partial != nil {
                guard loading else { return }
                apply(reply?.merging(fresh) ?? fresh)
            } else { apply(fresh) }
        }
    }

    func read(_ pane: Pane) async throws -> PaneReply {
        if demo { return Demo.read(pane) }
        return try JSONDecoder().decode(PaneReply.self, from: try await ask(["ask": "pane", "pc": pane.pc, "pane": pane.pane,
                                                                             "asking": pane.status == "blocked"]))
    }

    enum Delivery: String, Decodable {
        case sent, queued, held, accepted

        var label: String {
            switch self {
            case .sent: "Sent"
            case .queued: "Queued"
            case .held: "Held. Check Ovis on iPhone."
            case .accepted: "Accepted. Check the chat."
            }
        }
    }

    /// `stop`, or a composer `text` reply to the conversation shown.
    func send(_ action: String, to pane: Pane, text: String = "", command: UUID? = nil) async throws -> Delivery {
        if demo {
            try await Task.sleep(for: .milliseconds(600))
            return .sent
        }
        guard let agent = pane.agent else { throw Failure(errorDescription: "No agent in this pane.") }
        do {
            let data = try await ask(["ask": "send", "pc": pane.pc, "pane": pane.pane, "agent": agent, "action": action,
                                      "scope": pane.scope ?? "", "command": command?.uuidString ?? "", "text": text])
            struct Result: Decodable { let ok: Bool; let status: Delivery? }
            guard let result = try? JSONDecoder().decode(Result.self, from: data), result.ok else { throw Failure.unconfirmed }
            return result.status ?? .sent // Older iPhones return just {ok}.
        } catch let error as WCError where action == "text" && error.code != .notReachable {
            throw Failure.unconfirmed
        }
    }

    /// Picks `option` on the card `prompt`, or answers it with typed words.
    func answer(_ prompt: Prompt, option: Int?, text: String? = nil, on pane: Pane) async throws {
        if demo {
            try await Task.sleep(for: .milliseconds(600))
            return
        }
        var message: [String: Any] = ["ask": "answer", "pc": pane.pc, "pane": pane.pane, "prompt": prompt.id]
        if let option { message["option"] = option }
        if let text { message["text"] = text }
        _ = try await ask(message)
    }

    /// The iPhone's speech models, and the one its last dictation used.
    func speechModels() async throws -> SpeechModels {
        if demo { return SpeechModels(models: [SpeechModel(id: "typhoon", name: "Typhoon Realtime", badge: "TH"),
                                               SpeechModel(id: "parakeet", name: "Parakeet", badge: "EN")], last: "typhoon") }
        return try JSONDecoder().decode(SpeechModels.self, from: try await ask(["ask": "models"]))
    }

    /// The recording's words, as the iPhone's model `model` (empty: the iPhone's last) hears them. A message is capped
    /// near 64 KB, so the recording goes in pieces first.
    func transcribe(_ audio: Data, model: String) async throws -> String {
        if demo {
            try await Task.sleep(for: .seconds(1.5))
            return "ลองรันเทสต์อีกรอบ แล้วสรุปให้หน่อยว่าอะไรพัง"
        }
        let take = UUID().uuidString
        let size = 40_000
        let count = (audio.count + size - 1) / size
        guard count > 0 && count <= 8 else { throw Failure(errorDescription: "The recording is empty or too long.") }
        do {
            for seq in 0..<count {
                try Task.checkCancellation()
                let piece = audio.subdata(in: seq * size..<min(audio.count, (seq + 1) * size))
                _ = try await ask(["ask": "audio", "take": take, "seq": seq, "chunk": piece])
            }
            try Task.checkCancellation()
            struct Words: Decodable { let text: String }
            return try JSONDecoder().decode(Words.self, from: try await ask(["ask": "transcribe", "take": take, "count": count, "model": model])).text
        } catch {
            WCSession.default.sendMessage(["ask": "discard-audio", "take": take], replyHandler: nil, errorHandler: nil)
            throw error
        }
    }

    static func words(_ error: Error) -> String {
        if let failure = error as? WCError, failure.code == .notReachable { return "Can't reach the iPhone. Open Ovis there once." }
        return error.localizedDescription
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        guard state == .activated else { return }
        Task { await refresh() }
    }
}

/// How fresh what is shown is, without a number: a dot in a ring. The ring drains over 10 s and fills again as each
/// answer comes, with a ripple, so a working link beats; it is green while fresh, yellow once it ran out, red while
/// the iPhone does not answer.
struct FreshnessBar: View {
    @EnvironmentObject private var phone: Phone
    @State private var beat = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let age = phone.updated.map { context.date.timeIntervalSince($0) } ?? .infinity
            let left = max(0, min(1, 1 - age / 10))
            let color: Color = phone.failure != nil ? .red : left == 0 ? .yellow : .green
            ZStack {
                Circle().stroke(color.opacity(0.25), lineWidth: 2)
                Circle().trim(from: 0, to: phone.failure != nil ? 1 : left)
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.25), value: left)
                Circle().fill(color).frame(width: 6, height: 6)
                // the ripple of a fresh answer
                Circle().stroke(color, lineWidth: 1.5)
                    .phaseAnimator([false, true], trigger: beat) { ring, out in
                        ring.scaleEffect(out ? 1.9 : 0.6).opacity(out ? 0 : 0.8)
                    } animation: { out in out ? .easeOut(duration: 0.7) : nil }
            }
            .frame(width: 15, height: 15)
            .accessibilityLabel(phone.failure != nil ? "Not updating" : left == 0 ? "Not updated lately" : "Live")
        }
        .onChange(of: phone.updated) { _, _ in beat += 1 }
    }
}

// MARK: home

struct Home: View {
    @EnvironmentObject private var phone: Phone

    var body: some View {
        let agents = phone.agents
        let groups = Dictionary(grouping: agents) { Status.group($0.status) }
        // a workspace name that two rows share gets its tab, so the rows differ
        let shared = Set(Dictionary(grouping: agents, by: \.name).filter { $0.value.count > 1 }.keys)
        ScrollViewReader { scroll in
        List {
            if phone.reply != nil && agents.isEmpty {
                Text("No agents running").font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
            ForEach([0, 1, 2], id: \.self) { group in
                if let rows = groups[group], !rows.isEmpty {
                    Section(["Needs you", "Working", "Finished"][group]) {
                        ForEach(rows) { agent in
                            AgentRow(agent: agent, showTab: shared.contains(agent.name))
                        }
                    }
                    .id(["needs", "working", "finished"][group])
                }
            }
            if let idle = groups[3], !idle.isEmpty {
                // with nothing going on they are all there is to show; else they fold into one row
                if groups[0] == nil && groups[1] == nil && groups[2] == nil {
                    Section("Idle") {
                        ForEach(idle) { agent in AgentRow(agent: agent, showTab: shared.contains(agent.name)) }
                    }
                } else {
                    Section {
                        NavigationLink(value: Route.idle) {
                            Label("\(idle.count) idle", systemImage: "moon.zzz.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !phone.pcs.isEmpty {
                Section("Computers") {
                    ForEach(phone.pcs) { pc in
                        NavigationLink(value: Route.pc(pc.id)) { PcRow(pc: pc) }
                            .disabled(pc.error != nil && phone.reply?.workspaces.contains { $0.pc == pc.id } != true)
                    }
                }
                .id("computers")
            }
            if let failure = phone.failure, phone.reply != nil {
                Label(failure, systemImage: "iphone.slash")
                    .font(.caption2).foregroundStyle(.red)
                    .listRowBackground(Color.clear)
            }
        }
        .onAppear { if let target = Demo.scroll { scroll.scrollTo(target, anchor: .top) } }
        }
        .navigationTitle("Ovis")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { FreshnessBar() } }
        .overlay {
            if phone.reply == nil {
                if let failure = phone.failure {
                    Label(failure, systemImage: "iphone.slash").font(.footnote).foregroundStyle(.secondary).padding()
                } else {
                    ProgressView()
                }
            }
        }
    }
}

struct AgentRow: View {
    let agent: Pane
    var showTab = false

    var body: some View {
        NavigationLink(value: Route.pane(agent)) {
            HStack(spacing: 10) {
                Badge(status: agent.status)
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.name).font(.headline).lineLimit(1)
                    Text([agent.agent, agent.pcName, showTab ? agent.tab : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
        .listRowBackground(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Status.color(agent.status).opacity(Status.group(agent.status) == 0 ? 0.3 : 0.15)))
    }
}

struct IdleList: View {
    @EnvironmentObject private var phone: Phone

    var body: some View {
        let idle = phone.agents.filter { Status.group($0.status) == 3 }
        let shared = Set(Dictionary(grouping: idle, by: \.name).filter { $0.value.count > 1 }.keys)
        List(idle) { agent in AgentRow(agent: agent, showTab: shared.contains(agent.name)) }
            .navigationTitle("Idle")
            .overlay { if idle.isEmpty { Text("Nothing idle").foregroundStyle(.secondary) } }
    }
}

// MARK: browse: PC > workspace > tab > pane

struct ComputerPicker: View {
    @EnvironmentObject private var phone: Phone
    @Environment(\.dismiss) private var dismiss
    let current: String?
    let pick: (Pc) -> Void

    var body: some View {
        NavigationStack {
            List(phone.pcs.sorted { $0.id < $1.id }) { pc in
                let selected = pc.id == current
                if pc.error != nil && !selected {
                    PcRow(pc: pc)
                        .accessibilityElement(children: .combine)
                        .listRowBackground(Color.clear)
                } else {
                    Button { pick(pc) } label: { PcRow(pc: pc, selected: selected) }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .navigationTitle("Computers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
            .overlay { if phone.pcs.isEmpty { Text("No computers").foregroundStyle(.secondary) } }
            .onAppear {
                if phone.demo, let press = Demo.press,
                   let pc = phone.pcs.first(where: { press == "computer:\($0.id)" }) {
                    pick(pc)
                }
            }
        }
    }
}

struct PcRow: View {
    @EnvironmentObject private var phone: Phone
    let pc: Pc
    var selected = false

    var body: some View {
        let spaces = phone.reply?.workspaces.filter { $0.pc == pc.id }.count ?? 0
        HStack(spacing: 8) {
            Image(systemName: pc.error == nil ? "desktopcomputer" : "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(pc.name).font(.headline).lineLimit(2)
                Text(pc.error ?? (spaces == 1 ? "1 workspace" : "\(spaces) workspaces"))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(.primary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
    }
}

struct PcView: View {
    @EnvironmentObject private var phone: Phone
    let id: String

    var body: some View {
        let pc = phone.reply?.pcs.first { $0.id == id }
        let spaces = phone.reply?.workspaces.filter { $0.pc == id } ?? []
        List {
            if let error = pc?.error ?? (pc == nil ? "Computer unavailable" : nil) {
                Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red)
            }
            ForEach(spaces) { space in
                let tabs = phone.reply?.tabs.filter { $0.pc == space.pc && $0.workspace == space.id }.count ?? 0
                let inside = contents(phone.panes.filter { $0.pc == space.pc && $0.workspaceId == space.id }, tabs: tabs)
                NavigationLink(value: Route.space(space)) { Row(status: space.status, title: space.label, line: inside) }
            }
            if pc != nil && pc?.error == nil && spaces.isEmpty { Text("No workspaces").foregroundStyle(.secondary) }
        }
        .navigationTitle(pc?.name ?? "Computer")
    }
}

/// "2 tabs · pi, codex · shell", for a workspace or a tab
func contents(_ panes: [Pane], tabs: Int? = nil) -> String {
    var agents: [String] = []
    for agent in panes.compactMap(\.agent) where !agents.contains(agent) { agents.append(agent) }
    let shells = panes.filter { $0.agent == nil }.count
    var parts: [String] = []
    if let tabs { parts.append(tabs == 1 ? "1 tab" : "\(tabs) tabs") }
    if !agents.isEmpty { parts.append(agents.joined(separator: ", ")) }
    if shells > 0 { parts.append(shells == 1 ? "shell" : "\(shells) shells") }
    return parts.joined(separator: " · ")
}

struct Row: View {
    let status: String
    let title: String
    let line: String

    var body: some View {
        HStack(spacing: 10) {
            Badge(status: status)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline).lineLimit(1)
                Text(line).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

struct TabList: View {
    @EnvironmentObject private var phone: Phone
    let space: Space

    var body: some View {
        let tabs = phone.reply?.tabs.filter { $0.pc == space.pc && $0.workspace == space.id } ?? []
        List {
            ForEach(tabs) { tab in
                let panes = phone.panes.filter { $0.pc == tab.pc && $0.tabId == tab.id }
                let row = Row(status: tab.status, title: tab.label, line: contents(panes))
                // a tab of one pane opens that pane
                if panes.count == 1, let only = panes.first {
                    NavigationLink(value: Route.pane(only)) { row }
                } else {
                    NavigationLink(value: Route.tab(tab)) { row }
                }
            }
            if tabs.isEmpty { Text("No tabs").foregroundStyle(.secondary) }
        }
        .navigationTitle(space.label)
    }
}

struct PaneList: View {
    @EnvironmentObject private var phone: Phone
    let tab: Tab

    var body: some View {
        List(phone.panes.filter { $0.pc == tab.pc && $0.tabId == tab.id }) { pane in
            NavigationLink(value: Route.pane(pane)) {
                HStack(spacing: 10) {
                    Badge(status: pane.status, shell: pane.agent == nil)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pane.agent ?? "Shell").font(.headline)
                        Text(pane.agent == nil ? (pane.title ?? "") : Status.words(pane.status))
                            .font(.caption2).foregroundStyle(pane.agent == nil ? .secondary : Status.color(pane.status)).lineLimit(1)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .navigationTitle(tab.label)
    }
}

// MARK: one pane: its last words, Continue, and Stop while it works

struct PaneDetail: View {
    @EnvironmentObject private var phone: Phone
    @Environment(\.scenePhase) private var phase
    let pane: Pane
    @State private var read: PaneReply?
    @State private var failure: String?
    @State private var stopping = false
    @State private var receipt: Phone.Delivery?
    @State private var stopTarget: Pane?
    @State private var stopFailure: String?
    @State private var replying: Pane?

    init(pane: Pane) {
        self.pane = pane
        _replying = State(initialValue: Demo.reply ? pane : nil)
    }

    var body: some View {
        let now = phone.live(pane)
        let turns = read?.turns ?? []
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Header(pane: now)
                // what the agent waits on comes first, answered right here; the chat that led to it follows
                if let prompt = read?.prompt { PromptCard(prompt: prompt, pane: now) { await load() } }
                ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                    let last = index == turns.count - 1
                    TurnView(turn: turn, agent: now.agent ?? "", last: last, live: last && now.working, waiting: last && now.status == "blocked")
                }
                // the agent took the turn and has written nothing yet
                if now.working, turns.last?.role == "user" { WorkHead(title: "Working…", live: true) }
                if let screen = read?.screen { Screen(text: screen) }
                if read == nil && failure == nil { ProgressView().frame(maxWidth: .infinity).padding(.top) }
                if read != nil && turns.isEmpty && read?.screen == nil {
                    Text("Nothing said yet").font(.footnote).foregroundStyle(.secondary)
                }
                if let failure { Label(failure, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.red) }
                if let receipt, receipt != .sent {
                    Label(receipt.label, systemImage: "clock").font(.footnote)
                }
                // room to scroll the last words above the corner buttons
                if now.agent != nil { Color.clear.frame(height: 40) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // a chat opens at its newest words, and follows them while the agent writes
        .defaultScrollAnchor(Demo.top || read?.prompt != nil ? .top : .bottom)
        .navigationTitle(now.name)
        .toolbar {
            // the corners, out of the words' way: Stop on the left while it works, Continue on the right
            if now.agent != nil {
                ToolbarItemGroup(placement: .bottomBar) {
                    if now.working {
                        Button(role: .destructive) { stopTarget = now } label: {
                            if stopping { ProgressView() } else { Image(systemName: "stop.fill") }
                        }
                        .disabled(stopping)
                        .tint(.red)
                        .accessibilityLabel("Stop")
                    }
                    Spacer()
                    // while a card waits, its buttons are the answer: typed words would land in its menu
                    if read?.prompt == nil {
                        Button { replying = now } label: {
                            Image(systemName: receipt == .sent ? "checkmark" : "arrowshape.turn.up.left.fill")
                        }
                        .tint(receipt == .sent ? .green : .blue)
                        .accessibilityLabel(receipt?.label ?? "Reply")
                    }
                }
            }
        }
        .sheet(item: $replying) { selected in
            ReplySheet(pane: selected) { status in
                withAnimation { receipt = status }
            }
        }
        .task(id: receipt) {
            guard let receipt else { return }
            await phone.refresh()
            await load()
            try? await Task.sleep(for: .seconds(receipt == .sent ? 2 : 5))
            if !Task.isCancelled { withAnimation { self.receipt = nil } }
        }
        .confirmationDialog("Stop \(stopTarget?.agent ?? "it")?", isPresented: Binding(
            get: { stopTarget != nil }, set: { if !$0 { stopTarget = nil } }
        ), titleVisibility: .visible, presenting: stopTarget) { selected in
            Button("Stop", role: .destructive) { Task { await stop(selected) } }
        } message: { selected in
            Text("It stops what it is doing in \(selected.name).")
        }
        .alert("Stop not confirmed", isPresented: Binding(
            get: { stopFailure != nil }, set: { if !$0 { stopFailure = nil } }
        )) { Button("OK") {} } message: { Text(stopFailure ?? "") }
        .task(id: phase == .active) {
            guard phase == .active else { return }
            if let press = Demo.press {
                await load()
                // "stop" opens the confirmation; "stop!" is its Stop pressed
                if press == "stop" { stopTarget = now } else if press == "stop!" { await stop(now) }
            }
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func load() async {
        do {
            let fresh = try await phone.read(pane)
            if fresh != read { withAnimation { read = fresh } }
            failure = nil
        } catch {
            if read == nil { failure = Phone.words(error) }
        }
    }

    private func stop(_ selected: Pane) async {
        guard !stopping else { return }
        stopping = true
        defer { stopping = false }
        do {
            _ = try await phone.send("stop", to: selected)
            WKInterfaceDevice.current().play(.success)
            failure = nil
        } catch let error as Phone.Failure where error.code == "agent-idle" {
            // The turn ended while the confirmation was open. Refresh without sending an idle key.
        } catch {
            WKInterfaceDevice.current().play(.failure)
            stopFailure = Phone.words(error)
            return
        }
        await phone.refresh()
        await load()
    }
}

// MARK: reply: quick replies, typing, or speech

/// The words you send an agent, saved on the watch: "continue" until you add your own.
enum QuickReplies {
    static var all: [String] {
        get { UserDefaults.standard.stringArray(forKey: "quickReplies") ?? ["continue"] }
        set { UserDefaults.standard.set(newValue, forKey: "quickReplies") }
    }

    /// The speech model the watch asks for, "" for the iPhone's own last choice.
    static var model: String {
        get { UserDefaults.standard.string(forKey: "speechModel") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "speechModel") }
    }
}

/// Everything you can say to an agent, each with its words in plain sight: speak (the main way, on top), a quick
/// reply (one tap sends exactly the words shown), or type; and the voice model the iPhone writes speech down with.
struct ReplySheet: View {
    @EnvironmentObject private var phone: Phone
    @Environment(\.dismiss) private var dismiss
    let pane: Pane
    let onSent: (Phone.Delivery) -> Void
    @State private var replies = QuickReplies.all
    @State private var sending: String?
    @State private var failure: String?
    @State private var lastDraft: (text: String, command: UUID)?
    @State private var unconfirmed = false
    @State private var path: [String] = Demo.speak ? ["speak"] : []

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { scroll in
            List {
                Section {
                    NavigationLink(value: "speak") {
                        VStack(spacing: 6) {
                            Image(systemName: "mic.fill")
                                .font(.title2)
                                .frame(width: 54, height: 54)
                                .background(Color.blue, in: Circle())
                            Text("Speak").font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(Color.clear)
                }
                Section("Quick replies") {
                    ForEach(replies, id: \.self) { words in
                        Button { Task { await sendFromList(words) } } label: {
                            HStack {
                                Text(words).lineLimit(2)
                                Spacer()
                                if sending == words { ProgressView().frame(width: 18) } else {
                                    Image(systemName: "paperplane.fill").font(.caption).foregroundStyle(.blue)
                                }
                            }
                        }
                    }
                    .onDelete { rows in
                        replies.remove(atOffsets: rows)
                        QuickReplies.all = replies
                    }
                    TextFieldLink(prompt: Text("Words to keep")) {
                        Label("Add", systemImage: "plus").foregroundStyle(.secondary)
                    } onSubmit: { words in
                        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !words.isEmpty, !replies.contains(words) else { return }
                        replies.append(words)
                        QuickReplies.all = replies
                    }
                }
                Section {
                    TextFieldLink(prompt: Text("Reply to \(pane.agent ?? "it")")) {
                        Label("Type a reply", systemImage: "keyboard")
                    } onSubmit: { words in
                        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !words.isEmpty { Task { await sendFromList(words) } }
                    }
                    NavigationLink(value: "model") {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Voice model")
                                Text(QuickReplies.model.isEmpty ? "Same as iPhone" : QuickReplies.model.capitalized)
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "waveform") }
                    }
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.red)
                        .listRowBackground(Color.clear)
                }
                Color.clear.frame(height: 1).listRowBackground(Color.clear).id("end")
            }
            .onAppear { if Demo.scroll == "end" { scroll.scrollTo("end") } }
            .onChange(of: failure) { if failure != nil { scroll.scrollTo("end") } }
            }
            .disabled(sending != nil)
            .navigationTitle("Reply")
            .navigationDestination(for: String.self) { page in
                if page == "model" { ModelPicker() } else { Dictation(agent: pane.agent ?? "it") { words in try await send(words) } }
            }
        }
    }

    private func sendFromList(_ words: String) async {
        failure = nil
        do { try await send(words) }
        catch { failure = Phone.words(error) }
    }

    /// A retry of this draft uses the same command key so the host can replay its receipt without typing again.
    private func send(_ words: String) async throws {
        guard sending == nil else { return }
        if unconfirmed { throw Phone.Failure.unconfirmed }
        let command = (lastDraft?.text == words ? lastDraft?.command : nil) ?? UUID()
        lastDraft = (words, command)
        sending = words
        defer { sending = nil }
        do {
            let status = try await phone.send("text", to: pane, text: words, command: command)
            WKInterfaceDevice.current().play(status == .held ? .notification : .success)
            onSent(status)
            dismiss()
        } catch {
            if (error as? Phone.Failure)?.code == "submit-unconfirmed" { unconfirmed = true }
            WKInterfaceDevice.current().play(.failure)
            throw error
        }
    }
}

/// Which of the iPhone's models writes speech down: the iPhone's own last choice, or one named here.
struct ModelPicker: View {
    @EnvironmentObject private var phone: Phone
    @State private var models: SpeechModels?
    @State private var failure: String?
    @State private var chosen = QuickReplies.model

    var body: some View {
        List {
            if let models {
                let last = models.models.first { $0.id == models.last }?.name
                row(id: "", name: "Same as iPhone", detail: last)
                ForEach(models.models, id: \.self) { model in row(id: model.id, name: model.name, detail: model.badge) }
                if models.models.isEmpty { Text("No speech model in the iPhone app").font(.footnote).foregroundStyle(.secondary) }
            } else if let failure {
                Text(failure).font(.footnote).foregroundStyle(.red)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Voice model")
        .task {
            do { models = try await phone.speechModels() } catch { failure = Phone.words(error) }
        }
    }

    private func row(id: String, name: String, detail: String?) -> some View {
        Button {
            chosen = id
            QuickReplies.model = id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                    if let detail, !detail.isEmpty { Text(detail).font(.caption2).foregroundStyle(.secondary) }
                }
                Spacer()
                if chosen == id { Image(systemName: "checkmark").foregroundStyle(.blue) }
            }
        }
    }
}

/// Speak, then send: nothing records until you tap the mic; while it listens a ring moves with your voice and a line
/// shows the time used of 30 s, and a tap on the stop button ends it. The iPhone writes the words down, and you send
/// them, say it again, or go back.
struct Dictation: View {
    @EnvironmentObject private var phone: Phone
    @Environment(\.scenePhase) private var phase
    let agent: String
    let send: (String) async throws -> Void
    @State private var stage = Stage.ready
    @State private var recorder: AVAudioRecorder?
    @State private var recordingFile: URL?
    @State private var sessionActive = false
    @State private var work: Task<Void, Never>?
    @State private var deadline: Task<Void, Never>?
    @State private var sendFailure: String?
    @State private var level: CGFloat = 0
    @State private var started = Date()
    @State private var sending = false
    private static let longest: TimeInterval = 30

    enum Stage: Equatable { case ready, preparing, listening, writing, words(String), failed(String) }

    var body: some View {
        VStack(spacing: 10) {
            switch stage {
            case .ready:
                Button { work = Task { await listen() } } label: {
                    Image(systemName: "mic.fill")
                        .font(.title2)
                        .frame(width: 64, height: 64)
                        .background(Color.blue, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Start speaking")
                Text("Tap to speak").font(.headline)
                Text(QuickReplies.model.isEmpty ? "Your iPhone writes it down" : "\(QuickReplies.model.capitalized) writes it down")
                    .font(.caption2).foregroundStyle(.secondary)
            case .preparing:
                ProgressView()
                Text("Preparing microphone…").font(.footnote).foregroundStyle(.secondary)
            case .listening:
                TimelineView(.periodic(from: .now, by: 0.05)) { context in
                    let elapsed = context.date.timeIntervalSince(started)
                    VStack(spacing: 10) {
                        Button { finish() } label: {
                            ZStack {
                                Circle().fill(Color.red.opacity(0.25)).scaleEffect(1 + level * 0.5)
                                Circle().fill(Color.red).frame(width: 56, height: 56)
                                Image(systemName: "stop.fill").font(.title3)
                            }
                            .frame(width: 84, height: 84)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Done speaking")
                        Text("Listening…").font(.headline)
                        ProgressView(value: min(1, elapsed / Self.longest)).tint(.red)
                    }
                    .onChange(of: Int(elapsed * 20)) { _, _ in
                        recorder?.updateMeters()
                        let power = CGFloat(recorder?.averagePower(forChannel: 0) ?? -60)
                        withAnimation(.linear(duration: 0.05)) { level = max(0, min(1, (power + 50) / 45)) }
                    }
                }
            case .writing:
                ProgressView()
                Text("Writing it down…").font(.footnote).foregroundStyle(.secondary)
            case .words(let words):
                ScrollView {
                    VStack(spacing: 10) {
                        Text(words)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.blue.opacity(0.32), in: RoundedRectangle(cornerRadius: 13))
                        if let sendFailure { Text(sendFailure).font(.caption2).foregroundStyle(.red) }
                        Button { Task { await sendWords(words) } } label: {
                            if sending { ProgressView() } else { Label("Send to \(agent)", systemImage: "paperplane.fill") }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                        .disabled(sending)
                        Button { sendFailure = nil; stage = .ready } label: { Label("Say it again", systemImage: "arrow.counterclockwise") }
                            .disabled(sending)
                    }
                }
            case .failed(let words):
                Image(systemName: "exclamationmark.bubble").font(.title2).foregroundStyle(.orange)
                Text(words).font(.footnote).multilineTextAlignment(.center)
                Button { stage = .ready } label: { Label("Try again", systemImage: "mic.fill") }
            }
        }
        .navigationTitle("Speak")
        .onDisappear { cancelCapture() }
        .onChange(of: phase) { _, phase in
            if phase == .background && (stage == .preparing || stage == .listening) { cancelCapture() }
        }
    }

    private func listen() async {
        guard stage == .ready else { return }
        stage = .preparing
        level = 0
        if Demo.audio != nil {
            beginListening(for: 2)
            return
        }
        let granted = await AVAudioApplication.requestRecordPermission()
        guard !Task.isCancelled, stage == .preparing else { return }
        guard granted else {
            stage = .failed("Ovis may not use the microphone. Allow it in the watch's Settings > Privacy.")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            sessionActive = true
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("reply-\(UUID()).m4a")
            recordingFile = file
            let next = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
            ])
            recorder = next
            next.isMeteringEnabled = true
            guard next.record(forDuration: Self.longest) else { throw CocoaError(.fileWriteUnknown) }
            beginListening(for: Self.longest)
            WKInterfaceDevice.current().play(.start)
        } catch {
            _ = try? stopCapture()
            stage = .failed("Couldn't record: " + error.localizedDescription)
        }
    }

    private func beginListening(for duration: TimeInterval) {
        started = Date()
        stage = .listening
        deadline = Task {
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled { finish() }
        }
    }

    private func stopCapture(keepingAudio: Bool = false) throws -> Data? {
        deadline?.cancel()
        deadline = nil
        recorder?.stop()
        recorder = nil
        if sessionActive { try? AVAudioSession.sharedInstance().setActive(false) }
        sessionActive = false
        guard let file = recordingFile else { return nil }
        recordingFile = nil
        defer { try? FileManager.default.removeItem(at: file) }
        return keepingAudio ? try Data(contentsOf: file) : nil
    }

    private func cancelCapture() {
        work?.cancel()
        work = nil
        _ = try? stopCapture()
        if stage == .preparing || stage == .listening || stage == .writing { stage = .ready }
    }

    private func finish() {
        guard stage == .listening else { return }
        stage = .writing
        let audio: Data
        do {
            audio = try stopCapture(keepingAudio: true) ?? Data()
        } catch {
            stage = .failed(Phone.words(error))
            return
        }
        WKInterfaceDevice.current().play(.stop)
        work = Task {
            do {
                let words = try await phone.transcribe(audio, model: QuickReplies.model)
                try Task.checkCancellation()
                withAnimation { stage = .words(words) }
                if Demo.press == "send" {
                    try await Task.sleep(for: .seconds(3))
                    await sendWords(words)
                }
            } catch {
                if !Task.isCancelled { stage = .failed(Phone.words(error)) }
            }
        }
    }

    private func sendWords(_ words: String) async {
        guard !sending else { return }
        sending = true
        sendFailure = nil
        defer { sending = false }
        do { try await send(words) }
        catch { sendFailure = Phone.words(error) }
    }
}

/// The card a waiting agent shows, the web's prompt card on a wrist: what it asks (a command to allow shows as code),
/// then one button per answer, the recommended one filled, a refusal in red, the typed answer as a text field.
struct PromptCard: View {
    @EnvironmentObject private var phone: Phone
    let prompt: Prompt
    let pane: Pane
    let answered: () async -> Void
    @State private var sending: Int?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(prompt.title.isEmpty ? "\(pane.agent ?? "It") asks" : prompt.title,
                  systemImage: prompt.kind == "approval" ? "hand.raised.fill" : "questionmark.bubble.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
            if !prompt.question.isEmpty { Text(prompt.question).font(.footnote) }
            if !prompt.body.isEmpty {
                Text(prompt.body)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(6)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
            }
            if prompt.here {
                ForEach(Array(prompt.options.enumerated()), id: \.offset) { index, option in
                    if index == prompt.custom {
                        TextFieldLink(prompt: Text(option.label)) {
                            Label(option.label, systemImage: "keyboard").frame(maxWidth: .infinity)
                        } onSubmit: { words in
                            let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !words.isEmpty { Task { await pick(index, text: words) } }
                        }
                        .buttonStyle(.bordered)
                    } else {
                        button(index, option)
                    }
                }
            } else {
                Text("Several answers at once: answer it in Ovis.").font(.caption2).foregroundStyle(.secondary)
            }
            if let failure { Label(failure, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.red) }
        }
        .padding(10)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.5), lineWidth: 1))
        .disabled(sending != nil)
        .task {
            // -press pick:<n>: the simulator's tap on option n
            if let press = Demo.press, press.hasPrefix("pick:"), let index = Int(press.dropFirst(5)) {
                try? await Task.sleep(for: .seconds(3))
                await pick(index)
            }
        }
    }

    @ViewBuilder
    private func button(_ index: Int, _ option: Prompt.Option) -> some View {
        let refuses = option.label.range(of: #"^(deny|no|reject|cancel|don't|do not|abort|decline)\b"#,
                                         options: [.regularExpression, .caseInsensitive]) != nil
        let main = option.recommended || (index == 0 && !prompt.options.contains { $0.recommended })
        let label = VStack(spacing: 1) {
            if sending == index { ProgressView() } else {
                Text(option.label).font(.footnote.weight(main ? .semibold : .regular)).lineLimit(2)
                if !option.detail.isEmpty { Text(option.detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2) }
            }
        }
        .frame(maxWidth: .infinity)
        if main && !refuses {
            Button { Task { await pick(index) } } label: { label }.buttonStyle(.borderedProminent).tint(.orange)
        } else {
            Button { Task { await pick(index) } } label: { label }.buttonStyle(.bordered).tint(refuses ? .red : nil)
        }
    }

    private func pick(_ index: Int, text: String? = nil) async {
        sending = index
        defer { sending = nil }
        do {
            try await phone.answer(prompt, option: text == nil ? index : nil, text: text, on: pane)
            WKInterfaceDevice.current().play(.success)
            failure = nil
            await phone.refresh()
            await answered()
        } catch {
            WKInterfaceDevice.current().play(.failure)
            failure = Phone.words(error)
        }
    }
}

/// One line over the chat: the status in its color, then whose and where.
struct Header: View {
    let pane: Pane

    var body: some View {
        let color = pane.agent == nil ? Color.gray : Status.color(pane.status)
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(pane.agent == nil ? "Shell" : Status.words(pane.status)).foregroundStyle(color).fontWeight(.semibold)
            Text(pane.pcName).foregroundStyle(.secondary)
        }
        .font(.caption2)
        .lineLimit(1)
    }
}

/// One turn, drawn the way the web's chat draws it (apps/web/src/components/ChatTurn.tsx): what you said in a bubble on
/// the right; a stop, a compaction, a notice or ended tasks as a quiet line across; the agent's work (thinking, tool calls,
/// narration) folded into one block that says how it went, then its answer.
struct TurnView: View {
    let turn: Turn
    let agent: String
    let last: Bool
    let live: Bool
    let waiting: Bool

    var body: some View {
        let parts = turn.parts
        if let part = parts.first(where: { ["compact", "notice", "tasks", "wait"].contains($0.kind) }) {
            Divided(part: part)
        } else if let shell = parts.first(where: { $0.kind == "shell" }) {
            ShellRun(part: shell)
        } else if turn.role == "user" {
            UserBubble(parts: parts)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                Text(agent).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    if segment.work {
                        WorkBlock(parts: segment.parts, live: live && index == segments.count - 1, waiting: waiting,
                                  took: index == segments.lastIndex(where: \.work) ? took : nil)
                    } else {
                        ForEach(Array(segment.parts.enumerated()), id: \.offset) { _, part in Answer(part: part) }
                    }
                }
                if last, let when = ago(parseDate(turn.end ?? turn.at)) {
                    Text(when).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// Runs of work (thinking, tools, narration, skills) and of answer (the words it says to you), in order.
    private var segments: [(work: Bool, parts: [Part])] {
        turn.parts.reduce(into: []) { runs, part in
            let work = part.kind != "text" || part.aside == true
            if runs.last?.work == work { runs[runs.count - 1].parts.append(part) } else { runs.append((work, [part])) }
        }
    }

    /// "2m", how long the turn worked, as the web's "Worked for 2m"
    private var took: String? {
        guard let from = parseDate(turn.at), let to = parseDate(turn.end) else { return nil }
        let seconds = Int(to.timeIntervalSince(from))
        guard seconds > 0 else { return nil }
        return seconds < 60 ? "\(seconds)s" : seconds < 3600 ? "\(seconds / 60)m" : "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }
}

struct UserBubble: View {
    let parts: [Part]

    var body: some View {
        let text = parts.filter { $0.kind == "text" }.map(\.text).joined(separator: "\n")
        let pictures = parts.filter { $0.kind == "image" }.count
        HStack {
            Spacer(minLength: 26)
            VStack(alignment: .trailing, spacing: 3) {
                if pictures > 0 {
                    Label(pictures == 1 ? "Image" : "\(pictures) images", systemImage: "photo").font(.caption2).foregroundStyle(.secondary)
                }
                if !text.isEmpty { Text(text).font(.footnote).lineLimit(3) }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(Color.blue.opacity(0.32), in: RoundedRectangle(cornerRadius: 13))
        }
    }
}

/// The folded work block: one line that says how it went (Working…, Needs you, Worked for 2m), what it does now
/// and how many tools ran; a tap opens every step.
struct WorkBlock: View {
    let parts: [Part]
    let live: Bool
    let waiting: Bool
    let took: String?
    @State private var open = Demo.openWork

    var body: some View {
        let tools = parts.filter { $0.kind == "tool" }
        let failed = tools.filter { $0.state == "error" }.count
        // the step to show folded: the newest tool call, else the newest thought
        let step = parts.last { $0.kind == "tool" } ?? parts.last { $0.kind == "thinking" }
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                            .foregroundStyle(.secondary)
                        (Text(waiting ? "Needs you" : live ? "Working…" : took.map { "Worked for \($0)" } ?? "Worked")
                            .fontWeight(live || waiting ? .semibold : .regular)
                            .foregroundStyle(waiting ? Color.orange : live ? Color.cyan : Color.secondary)
                         + Text(tools.isEmpty ? "" : " · \(tools.count) tool\(tools.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                         + Text(failed > 0 ? " · \(failed) failed" : "").foregroundStyle(.red))
                            .lineLimit(1)
                    }
                    .font(.system(size: 12))
                    if !open, live || waiting, let step { Step(part: step, folded: true) }
                }
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in Step(part: part, folded: false) }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) { Rectangle().fill(.gray.opacity(0.35)).frame(width: 1) }
            }
        }
    }
}

/// One step of work: a thought, a tool call with its icon and verb, a line of narration, or a skill.
struct Step: View {
    let part: Part
    let folded: Bool

    var body: some View {
        switch part.kind {
        case "thinking":
            (Text(Image(systemName: "sparkles")) + Text(" ") + Text(part.text).italic())
                .font(.caption2).foregroundStyle(.secondary).lineLimit(folded ? 1 : 4)
        case "tool":
            let kind = ToolKind(part.name ?? "")
            HStack(spacing: 5) {
                Group {
                    if part.state == "pending" { ProgressView().scaleEffect(0.45) }
                    else { Image(systemName: kind.icon).foregroundStyle(part.state == "error" ? Color.red : kind.tint) }
                }
                .frame(width: 11, height: 11)
                .font(.system(size: 9, weight: .semibold))
                (Text(kind.verb ?? (part.name ?? "")).foregroundStyle(.primary) + Text(" " + part.text).foregroundStyle(.secondary))
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 10, design: .monospaced))
        case "skill":
            Label("Skill " + part.text, systemImage: "wand.and.stars").font(.caption2).foregroundStyle(.purple)
        default:
            Text(part.text).font(.caption2).foregroundStyle(.secondary).lineLimit(folded ? 1 : 4)
        }
    }
}

/// The web's tool icon kinds and verbs (apps/web/src/lib/toolMeta.ts, toolVerbs.ts), by the tool's name.
struct ToolKind {
    let icon: String
    let verb: String?
    let tint: Color

    init(_ name: String) {
        switch name.lowercased() {
        case "read", "read_file", "view_file", "cat", "open_file": (icon, verb, tint) = ("doc.text", "Read", .blue)
        case "edit", "multiedit", "notebookedit", "apply_patch", "patch", "edit_file": (icon, verb, tint) = ("pencil", "Edited", .orange)
        case "write", "write_file", "create_file": (icon, verb, tint) = ("square.and.pencil", "Wrote", .orange)
        case "bash", "exec", "exec_command", "shell", "shell_command", "local_shell", "run", "terminal":
            (icon, verb, tint) = ("terminal", "Ran", .green)
        case "grep", "glob", "find", "search", "rg", "ls", "list", "list_dir": (icon, verb, tint) = ("magnifyingglass", nil, .teal)
        case "webfetch", "websearch", "web_fetch", "web_search", "fetch", "browser": (icon, verb, tint) = ("globe", nil, .teal)
        case "task", "agent", "subagent", "dispatch_agent": (icon, verb, tint) = ("person.2", nil, .purple)
        case "todowrite", "todo", "todo_write", "update_plan": (icon, verb, tint) = ("checklist", nil, .gray)
        default: (icon, verb, tint) = ("wrench.and.screwdriver", nil, .gray)
        }
    }
}

/// What the agent says to you; a request that failed in red.
struct Answer: View {
    let part: Part

    var body: some View {
        if part.failed == true {
            Label(part.text, systemImage: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.red).lineLimit(3)
        } else {
            Text((try? AttributedString(markdown: part.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                 ?? AttributedString(part.text))
                .font(.footnote)
        }
    }
}

/// A quiet line across the chat: a stop, a compaction, a notice, background tasks that ended, a goal that waits.
struct Divided: View {
    let part: Part

    var body: some View {
        let (icon, words): (String, String) = switch part.kind {
        case "compact": ("arrow.down.right.and.arrow.up.left", "Conversation compacted")
        case "tasks": ("checkmark.circle", (part.count ?? 0) == 1 ? "1 task ended" : "\(part.count ?? 0) tasks ended")
        case "wait": ("hourglass", "Waiting on \(part.count ?? 0) background job\((part.count ?? 0) == 1 ? "" : "s")")
        default: part.source == "stopped" ? ("stop.circle", "Stopped") : ("bell", part.text)
        }
        (Text(Image(systemName: icon)) + Text(" " + words)
         + Text((part.bad ?? 0) > 0 ? " · \(part.bad!) failed" : "").foregroundStyle(.red))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
    }
}

/// A command you ran yourself in the agent's terminal (Claude's `!`), and the end of what it printed.
struct ShellRun: View {
    let part: Part

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("$ " + part.text).foregroundStyle(.primary)
            if let output = part.output, !output.isEmpty { Text(output).foregroundStyle(.secondary).lineLimit(4) }
        }
        .font(.system(size: 10, design: .monospaced))
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
    }
}

/// "Working…" before the agent has written anything back.
struct WorkHead: View {
    let title: String
    let live: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "ellipsis").symbolEffect(.variableColor.iterative, options: .repeating)
            Text(title).fontWeight(.semibold)
        }
        .font(.caption2)
        .foregroundStyle(.cyan)
    }
}

struct Screen: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(.green.opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.4)))
    }
}

// MARK: made-up PCs for the simulator (-demo)

enum Demo {
    static func pane(_ pc: String, _ pcName: String, _ id: String, _ space: String, _ spaceName: String, _ tab: String,
                     _ agent: String?, _ status: String, title: String? = nil) -> Pane {
        Pane(pc: pc, pcName: pcName, pane: id, workspaceId: space, tabId: tab, agent: agent, status: status,
             workspace: spaceName, tab: tabs.first { $0.id == tab }?.label, title: title)
    }

    static let tabs: [Tab] = [
            Tab(pc: "a", id: "t1", workspace: "w1", label: "Tab 1", status: "blocked"),
            Tab(pc: "a", id: "t2", workspace: "w2", label: "Tab 1", status: "working"),
            Tab(pc: "a", id: "t3", workspace: "w2", label: "Tab 2", status: "idle"),
            Tab(pc: "a", id: "t4", workspace: "w3", label: "Tab 1", status: "done"),
            Tab(pc: "b", id: "t5", workspace: "w4", label: "Tab 1", status: "working"),
            Tab(pc: "b", id: "t6", workspace: "w5", label: "Tab 1", status: "idle")
        ]

    static let list = ListReply(
        pcs: [Pc(id: "a", name: "studio", error: nil), Pc(id: "b", name: "build-vm", error: nil),
              Pc(id: "c", name: "nas", error: "Can't reach 10.0.0.20")],
        workspaces: [
            Space(pc: "a", id: "w1", label: "dotfiles", status: "blocked"),
            Space(pc: "a", id: "w2", label: "web-app", status: "working"),
            Space(pc: "a", id: "w3", label: "api", status: "done"),
            Space(pc: "b", id: "w4", label: "ovis", status: "working"),
            Space(pc: "b", id: "w5", label: "scratch", status: "idle")
        ],
        tabs: tabs,
        panes: [
            pane("a", "studio", "p1", "w1", "dotfiles", "t1", "claude", "blocked"),
            pane("a", "studio", "p2", "w2", "web-app", "t2", "pi", "working"),
            pane("a", "studio", "p3", "w2", "web-app", "t3", "pi", "idle"),
            pane("a", "studio", "p4", "w2", "web-app", "t3", nil, "unknown", title: "~/src/web-app"),
            pane("a", "studio", "p5", "w3", "api", "t4", "codex", "done"),
            pane("b", "build-vm", "p6", "w4", "ovis", "t5", "claude", "working"),
            pane("b", "build-vm", "p7", "w5", "scratch", "t6", "pi", "idle")
        ])

    static func read(_ pane: Pane) -> PaneReply {
        if pane.agent == nil { return PaneReply(screen: "$ git status\nOn branch main\nnothing to commit, working tree clean\n$ ") }
        let now = Date()
        func at(_ minutes: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutes * 60)) }
        func you(_ text: String, _ minutes: Double, picture: Bool = false) -> Turn {
            Turn(role: "user", at: at(minutes), parts: (picture ? [Part(kind: "image", text: "")] : []) + [Part(kind: "text", text: text)])
        }
        func tool(_ name: String, _ text: String, _ state: String = "ok") -> Part { Part(kind: "tool", text: text, name: name, state: state) }
        switch pane.status {
        case "blocked":
            return PaneReply(turns: [
                Turn(role: "assistant", at: at(30), parts: [Part(kind: "compact", text: "")]),
                you("pin nixpkgs to the release branch", 6),
                Turn(role: "assistant", at: at(6), end: at(4), parts: [
                    Part(kind: "thinking", text: "The flake input points at unstable. Pinning means changing the url, then the lock needs an update before a rebuild."),
                    tool("Read", "flake.nix"), tool("Grep", "nixpkgs.url"), tool("Edit", "flake.nix"),
                    Part(kind: "text", text: "I updated `flake.nix` to pin **nixpkgs** to the release branch. Now updating the lock."),
                    tool("bash", "nix flake update", "pending")
                ])
            ], prompt: Prompt(id: "demo", kind: "approval", title: "Permission required: bash", question: "",
                              body: "$ nix flake update && sudo nixos-rebuild switch",
                              options: [.init(label: "Allow once", detail: "", recommended: false),
                                        .init(label: "Allow all for this session", detail: "", recommended: false),
                                        .init(label: "Deny", detail: "", recommended: false)],
                              custom: -1, here: true))
        case "working":
            return PaneReply(turns: [
                Turn(role: "user", at: at(9), parts: [Part(kind: "shell", text: "git status --short", output: " M apps/host/routes/pane-routes.ts")]),
                you("Run the tests again and fix what fails", 5, picture: true),
                Turn(role: "assistant", at: at(5), parts: [
                    Part(kind: "skill", text: "test-runner"),
                    Part(kind: "text", text: "Running the host tests first.", aside: true),
                    tool("Bash", "bun test apps/host", "error"),
                    Part(kind: "thinking", text: "Three failures, all in pane-routes: the summary route now times out at 400 ms and the test expects the old budget."),
                    tool("Read", "apps/host/routes/pane-routes.ts"), tool("Edit", "apps/host/routes/pane-routes.ts"),
                    tool("Bash", "bun test apps/host", "pending")
                ])
            ])
        default:
            return PaneReply(turns: [
                you("make the watch refresh while it is open", 20),
                Turn(role: "assistant", at: at(20), end: at(18), parts: [
                    Part(kind: "text", text: "Error: 529 overloaded", failed: true),
                    tool("Edit", "OvisWatchApp.swift"),
                    Part(kind: "text", text: "Done. The watch now asks the iPhone every 3 seconds while its screen is on.")
                ]),
                Turn(role: "user", at: at(17), parts: [Part(kind: "notice", text: "", source: "stopped")]),
                Turn(role: "user", at: at(15), parts: [Part(kind: "tasks", text: "", count: 2, bad: 1)]),
                Turn(role: "user", at: at(12), parts: [Part(kind: "notice", text: "Background job finished: nix build", source: "async-result")])
            ])
        }
    }

    /// `-computers` opens the computer picker over the requested route.
    static let computers = ProcessInfo.processInfo.arguments.contains("-computers")

    /// `-press continue|stop|computer:<id>` uses the same action as its button.
    static var press: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-press"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    /// `-open`: work blocks start open, to see their steps in the simulator
    static let openWork = ProcessInfo.processInfo.arguments.contains("-open")

    /// `-reply` opens the reply sheet over the chat; `-speak` goes on to Speak; `-audio <path>` stands for the microphone
    static let reply = ProcessInfo.processInfo.arguments.contains("-reply") || speak
    static let speak = ProcessInfo.processInfo.arguments.contains("-speak")
    static var audio: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-audio"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    /// `-top`: a chat stays at its start, to see the first of it in the simulator
    static let top = ProcessInfo.processInfo.arguments.contains("-top")

    /// The part of home `-scroll` asks for (working, finished, computers), scrolled to.
    static var scroll: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-scroll"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    /// The page `-route` asks for, opened over home.
    static func route(_ phone: Phone) -> [Route] {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-route"), index + 1 < args.count else { return [] }
        let value = args[index + 1]
        if value == "idle" { return [.idle] }
        if value.hasPrefix("pc:") { return [.pc(String(value.dropFirst(3)))] }
        if value.hasPrefix("pane:"), let pane = phone.panes.first(where: { $0.pane == value.dropFirst(5) }) { return [.pane(pane)] }
        return []
    }
}
