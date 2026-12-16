import Foundation
import OSLog
import OvisSshCore
import OvisWireGuardC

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

    private static func lastError() -> String {
        guard let words = ovis_wg_error() else { return "" }
        defer { free(words) }
        return String(cString: words)
    }

    // MARK: the app's peer

    nonisolated(unsafe) private static var current: WireGuard?

    /// The config the app uses: wireguard.conf in its Documents folder.
    /// shortcut: a file, no settings screen yet; the config holds a private key, so it moves to the Keychain with one.
    public static var configURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("wireguard.conf")
    }

    /// Starts the peer from configURL when there is one and routes SSH through it. A config that does not start is
    /// logged and leaves dials as they were.
    public static func install() {
        guard let config = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        do {
            let peer = try WireGuard(config: config)
            current = peer
            SshConnection.route = { host, port in
                guard peer.covers(host) else { return (host, port) }
                return ("127.0.0.1", try peer.forward(host, port))
            }
            log.info("WireGuard is up")
        } catch {
            log.error("\(String(describing: error), privacy: .public)")
        }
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
}
