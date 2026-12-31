import Foundation
import Network

public enum ChannelError: Error { case closed, tooLarge, refused, malformed, timedOut }

/// Encrypted, ordered messages over TCP. Everything runs on `queue`.
///
/// Wire: u16 length, then a Noise message whose first plaintext byte says
/// whether more parts follow. Noise messages are at most 65535 bytes, so
/// larger ones are split.
final class ControlChannel: @unchecked Sendable {
    static let part = 65535 - 16 - 1
    static let largest = 24 << 20

    let connection: NWConnection
    private let queue: DispatchQueue
    private var noise: NoiseHandshake.Session
    private var partial = Data()
    private var closed = false
    var onMessage: ((ControlMessage) -> Void)?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection, _ noise: NoiseHandshake.Session, queue: DispatchQueue) {
        self.connection = connection; self.noise = noise; self.queue = queue
    }

    func start() { readNext() }

    func send(_ message: ControlMessage) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, let json = try? JSONEncoder().encode(message), json.count <= Self.largest else { return }
        var wire = Data(), rest = json[...]
        repeat {
            let chunk = rest.prefix(Self.part)
            rest = rest.dropFirst(chunk.count)
            guard let sealed = try? noise.send.seal(Data([rest.isEmpty ? 0 : 1]) + chunk) else { return close() }
            wire.appendLE(UInt16(sealed.count))
            wire += sealed
        } while !rest.isEmpty
        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        // Lets a final message leave before the connection goes away.
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        onClose?()
        onMessage = nil
        onClose = nil
    }

    private func readNext() {
        connection.readFrame { [weak self] frame in
            guard let self, !closed else { return }
            guard let frame, let plain = try? noise.receive.open(frame), let more = plain.first else { return close() }
            partial += plain.dropFirst()
            guard partial.count <= Self.largest else { return close() }
            if more == 0 {
                // An unknown message from a newer version is skipped, not fatal.
                if let m = try? JSONDecoder().decode(ControlMessage.self, from: partial) { onMessage?(m) }
                partial = Data()
            }
            if !closed { readNext() }
        }
    }
}

extension NWConnection {
    /// Exactly `count` bytes, or nil if the connection ended.
    func read(_ count: Int, _ done: @escaping @Sendable (Data?) -> Void) {
        receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
            done(data?.count == count ? data : nil)
        }
    }

    /// A u16 length and that many bytes.
    func readFrame(limit: Int = 65535, _ done: @escaping @Sendable (Data?) -> Void) {
        read(2) { [weak self] head in
            guard let self, let n: UInt16 = head?.readLE(at: 0), n > 0, n <= limit else { return done(nil) }
            read(Int(n), done)
        }
    }
}

enum Wire {
    static let magic = Data("BBL1".utf8)
    static let prologue = Data("bubble/1".utf8)
    static let port: UInt16 = 47600

    static func framed(_ d: Data) -> Data {
        var out = Data()
        out.appendLE(UInt16(d.count))
        return out + d
    }
    static var tcp: NWParameters {
        let o = NWProtocolTCP.Options()
        o.noDelay = true
        o.enableKeepalive = true
        o.keepaliveIdle = 5; o.keepaliveInterval = 2; o.keepaliveCount = 3
        return NWParameters(tls: nil, tcp: o)
    }
    static var udp: NWParameters {
        let p = NWParameters.udp
        p.serviceClass = .interactiveVideo
        return p
    }
}
