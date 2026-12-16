import Foundation
import Network
import OSLog
import OvisSshCore
import OvisWireGuardC
import Security
import UIKit

/// The app's own WireGuard peer, from a wg-quick config. Once installed, every SSH dial (SshConnection.route) to an
/// address in the config's AllowedIPs goes through it; every other dial goes as before.
public final class WireGuard: @unchecked Sendable {
    private static let log = Logger(subsystem: "ovis.wireguard", category: "tunnel")
    private let handle: Int32
    private let lock = NSLock()
    /// one loopback forward per far host:port, made on first use and kept
    private var forwards: [String: Int] = [:]

    public init(config: String) throws {
        let handle = config.withCString { ovis_wg_start(UnsafeMutablePointer(mutating: $0)) }
        guard handle > 0 else { throw SshFailure("wireguard", "WireGuard did not start: \(Self.lastError())") }
        self.handle = handle
    }

    deinit { ovis_wg_stop(handle) }

    public func covers(_ host: String) -> Bool {
        host.withCString { ovis_wg_covers(handle, UnsafeMutablePointer(mutating: $0)) } == 1
    }

    /// The 127.0.0.1 port that reaches host:port through the tunnel.
    public func forward(_ host: String, _ port: Int) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(host):\(port)"
        if let kept = forwards[key] { return kept }
        let local = host.withCString { ovis_wg_forward(handle, UnsafeMutablePointer(mutating: $0), Int32(port)) }
        guard local > 0 else { throw SshFailure("wireguard", "WireGuard could not carry \(key): \(Self.lastError())") }
        forwards[key] = Int(local)
        return Int(local)
    }

    /// How the peer stands now (tunnel.Status in Go).
    public struct Status: Decodable, Sendable {
        /// Unix seconds of the last handshake, 0 before the first
        public let handshake: Int64
        public let received: Int64
        public let sent: Int64
        public let endpoint: String

        public var handshakeDate: Date? { handshake > 0 ? Date(timeIntervalSince1970: TimeInterval(handshake)) : nil }
    }

    public func status() -> Status? {
        guard let text = ovis_wg_status(handle) else { return nil }
        defer { free(text) }
        return try? JSONDecoder().decode(Status.self, from: Data(String(cString: text).utf8))
    }

    /// Moves the peer to the phone's new network; connections through it stay up.
    public func rebind() {
        if ovis_wg_rebind(handle) != 1 { Self.log.error("rebind: \(Self.lastError(), privacy: .public)") }
    }

    private static func lastError() -> String {
        guard let words = ovis_wg_error() else { return "" }
        defer { free(words) }
        return String(cString: words)
    }

    // MARK: the app's peer

    /// What the app's peer is doing: no config, turned off, up, or a config that did not start (its words).
    public enum State: Equatable, Sendable {
        case none, off, on, failed(String)
    }

    /// Posted on the main queue whenever `state` or the config changes.
    public static let changed = Notification.Name("OvisWireGuardChanged")

    private static let shared = NSLock()
    /// one reload at a time: two would bind a ListenPort twice
    private static let reloading = NSLock()
    nonisolated(unsafe) private static var current: WireGuard?
    nonisolated(unsafe) private static var stateNow = State.none
    nonisolated(unsafe) private static var installed = false
    nonisolated(unsafe) private static var path: NWPathMonitor?
    nonisolated(unsafe) private static var lastPath: String?
    nonisolated(unsafe) private static var backgroundSince: Date?

    public static var state: State {
        shared.lock()
        defer { shared.unlock() }
        return stateNow
    }

    public static var peer: WireGuard? {
        shared.lock()
        defer { shared.unlock() }
        return current
    }

    /// The wg-quick file an earlier build read, in the app's Documents folder (seen in Files). install() moves its
    /// words into the Keychain; the file itself is left for the person to delete (WireGuard screen).
    public static var legacyFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("wireguard.conf")
    }

    public static var legacyFileExists: Bool { FileManager.default.fileExists(atPath: legacyFileURL.path) }

    /// The config, kept in the Keychain for this device only, readable after the first unlock: a watch that wakes
    /// the app while the phone is locked still gets its tunnel.
    public static var config: String? { Keychain.read() }

    /// Whether the person wants the peer up (the screen's switch); on unless turned off.
    public static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "OvisWireGuard.enabled") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "OvisWireGuard.enabled")
            reload()
        }
    }

    /// Once, at launch: routes SSH dials through whatever peer is current, takes in an earlier build's file, starts the
    /// peer, and starts it afresh after a network change or a long sleep (a new handshake, the endpoint's name
    /// looked up again: wireguard-go's timers do not count the time the phone slept).
    public static func install() {
        shared.lock()
        let first = !installed
        installed = true
        shared.unlock()
        guard first else { return }
        SshConnection.route = { host, port in
            // a start that failed (no network at launch, the endpoint's name not found) is tried again by the next dial
            if WireGuard.peer == nil, case .failed = WireGuard.state { reload() }
            guard let peer = WireGuard.peer, peer.covers(host) else { return (host, port) }
            return ("127.0.0.1", try peer.forward(host, port))
        }
        if Keychain.read() == nil, let text = try? String(contentsOf: legacyFileURL, encoding: .utf8), !text.isEmpty {
            try? Keychain.write(text)
        }
        reload()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { update in
            // the interface routes go out of (Wi-Fi, cellular): a change of it is a new network; others coming and going is not
            let now = update.status == .satisfied ? update.availableInterfaces.first.map { "\($0.type)\($0.name)" } ?? "none" : "none"
            shared.lock()
            let before = lastPath
            lastPath = now
            shared.unlock()
            guard before != nil, before != now, now != "none" else { return }
            log.info("network changed (\(now, privacy: .public))")
            // the peer roams to the new network, its connections kept; one that never started is started again
            if let peer = WireGuard.peer { peer.rebind() } else { reload() }
        }
        monitor.start(queue: DispatchQueue(label: "ovis.wireguard.path"))
        path = monitor
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            shared.lock()
            backgroundSince = Date()
            shared.unlock()
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            shared.lock()
            let since = backgroundSince
            backgroundSince = nil
            shared.unlock()
            if let since, Date().timeIntervalSince(since) > 120 { DispatchQueue.global().async { reload() } }
        }
    }

    /// Stops the peer there is and starts the config again, if there is one and it is wanted. Forwards made through
    /// the old peer end with it: an SSH connection on one fails, and its owner dials again (through the new one).
    public static func reload() {
        reloading.lock()
        defer { reloading.unlock() }
        let text = Keychain.read()
        let wanted = enabled
        var next: WireGuard?
        var state = State.none
        if let text, !text.isEmpty {
            if !wanted {
                state = .off
            } else {
                // the old peer goes first: a config with a ListenPort could not bind it twice
                shared.lock()
                current = nil
                shared.unlock()
                do {
                    next = try WireGuard(config: text)
                    state = .on
                } catch {
                    state = .failed((error as? SshFailure)?.message ?? error.localizedDescription)
                }
            }
        }
        shared.lock()
        current = next
        stateNow = state
        shared.unlock()
        log.info("WireGuard \(String(describing: state), privacy: .public)")
        DispatchQueue.main.async { NotificationCenter.default.post(name: changed, object: nil) }
    }

    /// Checks `text` by parsing and starting it, then keeps it in the Keychain and makes it the app's peer (on).
    /// Throws the words of what is wrong with it, and keeps the config there was.
    public static func save(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = summary(text)
        guard text.contains("[Interface]"), text.contains("[Peer]"), !summary.addresses.isEmpty else {
            throw SshFailure("wireguard", "That is not a WireGuard config: it needs an [Interface] with an Address and a [Peer].")
        }
        // a trial start, without the running peer's ListenPort clash: it is dropped at once
        let trial = text.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("listenport") }.joined(separator: "\n")
        _ = try WireGuard(config: trial)
        try Keychain.write(text)
        UserDefaults.standard.set(true, forKey: "OvisWireGuard.enabled")
        reload()
    }

    /// Forgets the config (and an earlier build's file, which would be taken in again at the next launch) and stops the peer.
    public static func remove() {
        Keychain.delete()
        try? FileManager.default.removeItem(at: legacyFileURL)
        reload()
    }

    /// A check without credentials: reads host:port's SSH host key (through the tunnel when it covers the address).
    /// Answers the key's algorithm and the words of what happened.
    public static func probe(host: String, port: Int) async -> String {
        let check = SshConnection.HostKeyCheck()
        do {
            try await SshConnection.readHostKey(host: host, port: port, check: check)
        } catch {
            // reading the key refuses the connection on purpose: a key seen is success
            if !check.seenAlgorithm.isEmpty { return "ok: \(host):\(port) has a \(check.seenAlgorithm) key" }
            return "failed: \(error)"
        }
        return check.seenAlgorithm.isEmpty ? "failed: no key seen" : "ok: \(check.seenAlgorithm)"
    }

    /// What a config says, for the screen (never its private key): addresses, DNS, and the peer's endpoint, allowed IPs
    /// and public key.
    public struct Summary: Equatable, Sendable {
        public var addresses: [String] = []
        public var dns: [String] = []
        public var endpoint = ""
        public var allowed: [String] = []
        public var publicKey = ""
    }

    public static func summary(_ text: String) -> Summary {
        var summary = Summary()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let items = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            switch key {
            case "address": summary.addresses += items
            case "dns": summary.dns += items
            case "endpoint": summary.endpoint = value
            case "allowedips": summary.allowed += items
            case "publickey": summary.publicKey = value
            default: break
            }
        }
        return summary
    }
}

/// The config in the Keychain: one generic password, this device only, readable after the first unlock.
enum Keychain {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "sh.ovis.wireguard",
        kSecAttrAccount as String: "config",
    ]

    static func read() -> String? {
        var query = base
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ text: String) throws {
        let data = Data(text.utf8)
        let updated = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw SshFailure("internal", "The Keychain refused the config (\(added))") }
    }

    static func delete() {
        SecItemDelete(base as CFDictionary)
    }
}
