import CryptoKit
import Foundation

public enum MediaError: Error { case truncated, wrongSession, replayed }

/// Datagram: session u32 | counter u64 | ChaCha20-Poly1305(payload).
/// The 12-byte header is authenticated. The 32-byte master key is random per
/// session and is sent by the host over the control channel.
public enum MediaKeys {
    public enum Direction: String, Sendable { case clientToHost = "bubble c2h", hostToClient = "bubble h2c" }

    static func key(master: Data, _ direction: Direction) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: master), salt: Data(),
            info: Data(direction.rawValue.utf8), outputByteCount: 32)
    }
}

public struct MediaSealer: Sendable {
    public static let overhead = 12 + 16
    private let session: UInt32
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    public init(session: UInt32, master: Data, direction: MediaKeys.Direction) {
        self.session = session
        key = MediaKeys.key(master: master, direction)
    }

    public mutating func seal(_ payload: Data) throws -> Data {
        var packet = Data(capacity: payload.count + Self.overhead)
        packet.appendLE(session)
        packet.appendLE(counter)
        let box = try ChaChaPoly.seal(payload, using: key, nonce: noiseNonce(counter), authenticating: packet)
        counter += 1
        packet += box.ciphertext
        packet += box.tag
        return packet
    }
}

public struct MediaOpener: Sendable {
    private let session: UInt32
    private let key: SymmetricKey
    private var window = ReplayWindow()
    /// Packets that arrived, and how many were sent up to the newest of them.
    public private(set) var received: UInt64 = 0, sent: UInt64 = 0

    public init(session: UInt32, master: Data, direction: MediaKeys.Direction) {
        self.session = session
        key = MediaKeys.key(master: master, direction)
    }

    public mutating func open(_ packet: Data) throws -> Data {
        guard packet.count >= MediaSealer.overhead,
              let id: UInt32 = packet.readLE(at: 0), let counter: UInt64 = packet.readLE(at: 4)
        else { throw MediaError.truncated }
        guard id == session else { throw MediaError.wrongSession }
        guard window.wouldAccept(counter) else { throw MediaError.replayed }
        let payload = try openChaCha(packet.dropFirst(12), key: key, counter: counter, aad: packet.prefix(12))
        window.record(counter) // only once authenticated, so forgeries can't move the window
        received += 1
        sent = max(sent, counter + 1)
        return payload
    }
}

/// Accepts each counter once, tolerating reordering of up to 1024 packets.
struct ReplayWindow: Sendable {
    static let size: UInt64 = 1024
    private var highest: UInt64?
    private var seen = [UInt64](repeating: 0, count: Int(size / 64))

    func wouldAccept(_ c: UInt64) -> Bool {
        guard let highest else { return true }
        if c > highest { return true }
        if highest - c >= Self.size { return false }
        return seen[Int(c % Self.size / 64)] & (1 << (c % 64)) == 0
    }

    mutating func record(_ c: UInt64) {
        if let highest, c > highest {
            if c - highest >= Self.size {
                for i in seen.indices { seen[i] = 0 }
            } else {
                for skipped in (highest + 1)...c { seen[Int(skipped % Self.size / 64)] &= ~(1 << (skipped % 64)) }
            }
        }
        highest = max(highest ?? c, c)
        seen[Int(c % Self.size / 64)] |= 1 << (c % 64)
    }
}
