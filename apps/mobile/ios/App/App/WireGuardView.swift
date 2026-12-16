import OvisSshCore
import OvisWireGuard
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

/// The WireGuard screen (the connect page's SSH tab opens it: OvisSsh `wireguard`): the app's own peer, for SSH PCs on
/// a network only WireGuard reaches. It says whether the peer is up and when it last heard the far side, what the
/// config reaches, and which saved PCs go through it (each checked on a tap); it takes a config from a file, the
/// clipboard or a QR code, turns the peer off and on, and forgets it. Nothing else on the phone goes through it.
@MainActor
final class WireGuardModel: ObservableObject {
    @Published var state = WireGuard.state
    @Published var summary: WireGuard.Summary?
    @Published var status: WireGuard.Status?
    @Published var enabled = WireGuard.enabled
    @Published var legacyFile = WireGuard.legacyFileExists
    @Published var message: String?
    @Published var checks: [String: String] = [:]
    @Published var checking: Set<String> = []
    private var watching: NSObjectProtocol?
    private var ticking: Task<Void, Never>?

    init() {
        refresh()
        watching = NotificationCenter.default.addObserver(forName: WireGuard.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let watching { NotificationCenter.default.removeObserver(watching) }
        ticking?.cancel()
    }

    /// The handshake time and byte counts, read again every second while the screen shows.
    func tick() {
        ticking?.cancel()
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                self?.status = WireGuard.peer?.status()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func stop() { ticking?.cancel() }

    func refresh() {
        state = WireGuard.state
        enabled = WireGuard.enabled
        summary = WireGuard.config.map(WireGuard.summary)
        status = WireGuard.peer?.status()
        legacyFile = WireGuard.legacyFileExists
    }

    /// The saved SSH PCs whose address the config reaches: these go through the peer.
    var reached: [SshPcs.Pc] {
        guard let peer = WireGuard.peer else { return [] }
        return OvisSsh.store.list().filter { peer.covers($0.host) }
    }

    func take(_ text: String) {
        do {
            try WireGuard.save(text)
            message = SshWords.text("wg_saved")
            checks = [:]
        } catch {
            message = SshWords.text("wg_refused", (error as? SshFailure)?.message ?? error.localizedDescription)
        }
        refresh()
    }

    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            message = SshWords.text("wg_clipboard_empty")
            return
        }
        take(text)
    }

    func open(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            message = SshWords.text("wg_file_unreadable")
            return
        }
        take(text)
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        // off the main thread: starting looks the endpoint's name up (the screen hears WireGuard.changed)
        DispatchQueue.global().async { WireGuard.enabled = on }
    }

    func remove() {
        WireGuard.remove()
        message = nil
        checks = [:]
        refresh()
    }

    func deleteLegacyFile() {
        try? FileManager.default.removeItem(at: WireGuard.legacyFileURL)
        refresh()
    }

    /// Reads the PC's SSH host key through the tunnel: no sign-in, only proof the far side answers.
    func check(_ pc: SshPcs.Pc) {
        checking.insert(pc.origin)
        Task {
            let words = await WireGuard.probe(host: pc.host, port: pc.port)
            checking.remove(pc.origin)
            checks[pc.origin] = words.hasPrefix("ok") ? "ok" : String(words.dropFirst("failed: ".count))
        }
    }
}

struct WireGuardView: View {
    @ObservedObject var model: WireGuardModel
    let close: () -> Void
    @State private var importing = false
    @State private var scanning = false
    @State private var askRemove = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("WireGuard").font(.title.bold()).foregroundColor(SshSetupView.strong)
                    Spacer()
                    Button(SshWords.text("wg_done"), action: close).buttonStyle(SshSetupView.Plain())
                }
                note(SshWords.text("wg_note"))
                if model.summary == nil { empty } else { configured }
                if let message = model.message { note(message).accessibilityIdentifier("wg_message") }
                if model.legacyFile && model.summary != nil {
                    note(SshWords.text("wg_legacy_note"))
                    Button(SshWords.text("wg_legacy_delete")) { model.deleteLegacyFile() }.buttonStyle(SshSetupView.Plain())
                }
            }
            .padding(20)
        }
        .background(SshSetupView.background.ignoresSafeArea())
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { model.open(url) }
        }
        .sheet(isPresented: $scanning) {
            QrScanner { text in
                scanning = false
                model.take(text)
            } cancel: { scanning = false }
        }
        .alert(SshWords.text("wg_remove_title"), isPresented: $askRemove) {
            Button(SshWords.text("wg_remove"), role: .destructive) { model.remove() }
            Button(SshWords.text("ssh_cancel"), role: .cancel) {}
        } message: {
            Text(SshWords.text("wg_remove_note"))
        }
        .onAppear { model.tick() }
        .onDisappear { model.stop() }
    }

    /// No config yet: the three ways to bring one.
    private var empty: some View {
        VStack(alignment: .leading, spacing: 10) {
            note(SshWords.text("wg_empty_note"))
            sources
        }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { importing = true } label: { Label(SshWords.text("wg_from_file"), systemImage: "doc") }
                .buttonStyle(SshSetupView.Plain()).accessibilityIdentifier("wg_from_file")
            Button { model.paste() } label: { Label(SshWords.text("wg_from_clipboard"), systemImage: "doc.on.clipboard") }
                .buttonStyle(SshSetupView.Plain()).accessibilityIdentifier("wg_from_clipboard")
            if QrScanner.available {
                Button { scanning = true } label: { Label(SshWords.text("wg_from_qr"), systemImage: "qrcode.viewfinder") }
                    .buttonStyle(SshSetupView.Plain())
            }
        }
    }

    private var configured: some View {
        VStack(alignment: .leading, spacing: 12) {
            stateCard
            Toggle(isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) })) {
                Text(SshWords.text("wg_switch")).foregroundColor(SshSetupView.text)
            }
            .tint(SshSetupView.accent)
            .accessibilityIdentifier("wg_switch")
            if let summary = model.summary { details(summary) }
            pcs
            Text(SshWords.text("wg_replace")).font(.subheadline).foregroundColor(SshSetupView.text).padding(.top, 8)
            sources
            Button(role: .destructive) { askRemove = true } label: { Text(SshWords.text("wg_remove")).foregroundColor(.red) }
                .buttonStyle(SshSetupView.Plain()).padding(.top, 8)
        }
    }

    /// Up and talking (a handshake under 3 minutes old: WireGuard renews one every 2), up and waiting for the first,
    /// up but not heard lately, off, or not started (why).
    private var stateCard: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let (color, title, detail) = describe(context.date)
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(color).frame(width: 10, height: 10).padding(.top, 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundColor(SshSetupView.strong).accessibilityIdentifier("wg_state")
                    if let detail { Text(detail).font(.subheadline).foregroundColor(SshSetupView.muted).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(SshSetupView.elevated))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(SshSetupView.border, lineWidth: 1))
        }
    }

    private func describe(_ now: Date) -> (Color, String, String?) {
        switch model.state {
        case .none: return (.gray, SshWords.text("wg_state_none"), nil)
        case .off: return (.gray, SshWords.text("wg_state_off"), SshWords.text("wg_state_off_note"))
        case .failed(let words): return (.red, SshWords.text("wg_state_failed"), words)
        case .on:
            let traffic = model.status.map { SshWords.text("wg_traffic", bytes($0.received), bytes($0.sent)) }
            guard let at = model.status?.handshakeDate else {
                return (.orange, SshWords.text("wg_state_waiting"), SshWords.text("wg_state_waiting_note"))
            }
            let age = max(0, Int(now.timeIntervalSince(at)))
            let ago = age < 60 ? SshWords.text("wg_seconds", "\(age)") : SshWords.text("wg_minutes", "\(age / 60)")
            let heard = SshWords.text("wg_heard", ago) + (traffic.map { " · " + $0 } ?? "")
            return age < 180 ? (.green, SshWords.text("wg_state_on"), heard) : (.orange, SshWords.text("wg_state_quiet"), heard)
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .binary)
    }

    private func details(_ summary: WireGuard.Summary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            row("wg_endpoint", summary.endpoint.isEmpty ? "—" : summary.endpoint)
            row("wg_reaches", summary.allowed.joined(separator: ", "))
            row("wg_address", summary.addresses.joined(separator: ", "))
            if !summary.publicKey.isEmpty { row("wg_peer_key", String(summary.publicKey.prefix(12)) + "…") }
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(SshWords.text(key)).font(.subheadline).foregroundColor(SshSetupView.muted).frame(width: 96, alignment: .leading)
            Text(value).font(.system(.subheadline, design: .monospaced)).foregroundColor(SshSetupView.text).textSelection(.enabled)
        }
    }

    /// The saved SSH PCs this config reaches, each with a check.
    private var pcs: some View {
        let reached = model.reached
        return VStack(alignment: .leading, spacing: 6) {
            Text(SshWords.text("wg_pcs")).font(.subheadline).foregroundColor(SshSetupView.text).padding(.top, 8)
            if reached.isEmpty { note(SshWords.text("wg_pcs_none")) }
            ForEach(reached, id: \.origin) { pc in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(pc.user)@\(pc.host)").foregroundColor(SshSetupView.text)
                        if let result = model.checks[pc.origin] {
                            Text(result == "ok" ? SshWords.text("wg_check_ok") : result)
                                .font(.caption).foregroundColor(result == "ok" ? .green : .red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if model.checking.contains(pc.origin) {
                        ProgressView()
                    } else {
                        Button(SshWords.text("wg_check")) { model.check(pc) }.buttonStyle(SshSetupView.Plain())
                    }
                }
            }
        }
    }

    private func note(_ words: String) -> some View {
        Text(words).font(.subheadline).foregroundColor(SshSetupView.muted).fixedSize(horizontal: false, vertical: true)
    }
}

/// A WireGuard QR code (the text of a wg-quick config, as the WireGuard apps and most routers show it), read with
/// VisionKit's scanner where the phone has one (iOS 16, a camera: never in the simulator).
struct QrScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    let cancel: () -> Void

    static var available: Bool {
        if #available(iOS 16, *) { return DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
        return false
    }

    func makeUIViewController(context: Context) -> UIViewController {
        guard #available(iOS 16, *) else { return UIViewController() }
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        let holder = UINavigationController(rootViewController: scanner)
        scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { _ in cancel() })
        return holder
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }
    }
}

@available(iOS 16, *)
extension QrScanner.Coordinator: DataScannerViewControllerDelegate {
    func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
        for case .barcode(let code) in items {
            guard !done, let text = code.payloadStringValue, text.contains("[Interface]") else { continue }
            done = true
            scanner.stopScanning()
            found(text)
        }
    }
}

/// The WireGuard screen as a sheet over the SSH setup screen, keeping its model while it shows.
struct WireGuardSheet: View {
    @StateObject private var model = WireGuardModel()
    let close: () -> Void

    var body: some View { WireGuardView(model: model, close: close) }
}

/// The WireGuard screen as a sheet over the app.
final class WireGuardController: UIHostingController<WireGuardView> {
    init() {
        weak var shown: WireGuardController?
        super.init(rootView: WireGuardView(model: WireGuardModel(), close: { shown?.dismiss(animated: true) }))
        shown = self
        modalPresentationStyle = .pageSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a storyboard") }
}
