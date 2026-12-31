import CryptoKit
import Foundation

public enum NoiseError: Error { case truncated, badKey, wrongTurn, nonceExhausted }

/// One direction of an established Noise session. Nonces are implicit, so
/// messages must arrive in order; this is for the TCP control channel.
public struct NoiseCipher: Sendable {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    public mutating func seal(_ plaintext: Data, aad: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: noiseNonce(counter), authenticating: aad)
        try advance()
        return box.ciphertext + box.tag
    }

    public mutating func open(_ message: Data, aad: Data = Data()) throws -> Data {
        let plaintext = try openChaCha(message, key: key, counter: counter, aad: aad)
        try advance()
        return plaintext
    }

    private mutating func advance() throws {
        guard counter < UInt64.max - 1 else { throw NoiseError.nonceExhausted }
        counter += 1
    }
}

func noiseNonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
    var bytes = Data(count: 4)
    bytes.appendLE(counter)
    return try! ChaChaPoly.Nonce(data: bytes) // always 12 bytes
}

func openChaCha(_ message: Data, key: SymmetricKey, counter: UInt64, aad: Data) throws -> Data {
    guard message.count >= 16 else { throw NoiseError.truncated }
    let box = try ChaChaPoly.SealedBox(
        nonce: noiseNonce(counter), ciphertext: message.dropLast(16), tag: message.suffix(16))
    return try ChaChaPoly.open(box, using: key, authenticating: aad)
}

/// Noise_IK_25519_ChaChaPoly_SHA256, or Noise_IKpsk2 when `psk` is given.
/// The psk is the single-use pairing secret from the host's QR code.
public struct NoiseHandshake: Sendable {
    public typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
    public typealias PublicKey = Curve25519.KeyAgreement.PublicKey

    public struct Session: Sendable {
        public var send: NoiseCipher
        public var receive: NoiseCipher
        public let handshakeHash: Data
    }

    private let initiator: Bool
    private let s: PrivateKey
    private let psk: Data?
    private var e: PrivateKey
    private var re: PublicKey?
    /// Set from the start for the client; learned from message 1 by the host.
    public private(set) var remoteStatic: PublicKey?

    private var ck: Data
    private var h: Data
    private var key: SymmetricKey?
    private var n: UInt64 = 0
    private var step = 0

    public static func client(
        identity: PrivateKey, host: PublicKey, prologue: Data, psk: Data? = nil,
        ephemeral: PrivateKey = PrivateKey()
    ) throws -> NoiseHandshake {
        try .init(initiator: true, s: identity, rs: host, prologue: prologue, psk: psk, e: ephemeral)
    }

    public static func host(
        identity: PrivateKey, prologue: Data, psk: Data? = nil, ephemeral: PrivateKey = PrivateKey()
    ) throws -> NoiseHandshake {
        try .init(initiator: false, s: identity, rs: nil, prologue: prologue, psk: psk, e: ephemeral)
    }

    private init(
        initiator: Bool, s: PrivateKey, rs: PublicKey?, prologue: Data, psk: Data?, e: PrivateKey
    ) throws {
        if let psk, psk.count != 32 { throw NoiseError.badKey }
        self.initiator = initiator
        self.s = s
        self.psk = psk
        self.e = e
        remoteStatic = rs
        let name = Data((psk == nil ? "Noise_IK_25519_ChaChaPoly_SHA256"
                                    : "Noise_IKpsk2_25519_ChaChaPoly_SHA256").utf8)
        h = name.count <= 32 ? name + Data(count: 32 - name.count) : Data(SHA256.hash(data: name))
        ck = h
        mixHash(prologue)
        mixHash((rs ?? s.publicKey).rawRepresentation)
    }

    // MARK: Message 1, client to host: e, es, s, ss

    public mutating func writeFirst(_ payload: Data) throws -> Data {
        guard initiator, step == 0, let rs = remoteStatic else { throw NoiseError.wrongTurn }
        var out = writeEphemeral()
        try mixDH(e, rs)
        out += try encryptAndHash(s.publicKey.rawRepresentation)
        try mixDH(s, rs)
        out += try encryptAndHash(payload)
        step = 1
        return out
    }

    public mutating func readFirst(_ message: Data) throws -> Data {
        guard !initiator, step == 0 else { throw NoiseError.wrongTurn }
        guard message.count >= 32 + 48 + 16 else { throw NoiseError.truncated }
        let m = Data(message)
        let ephemeral = try readEphemeral(m[0..<32])
        try mixDH(s, ephemeral)
        let rs = try PublicKey(rawRepresentation: decryptAndHash(m[32..<80]))
        remoteStatic = rs
        try mixDH(s, rs)
        let payload = try decryptAndHash(m[80...])
        step = 1
        return payload
    }

    // MARK: Message 2, host to client: e, ee, se, [psk]

    public mutating func writeSecond(_ payload: Data) throws -> (message: Data, session: Session) {
        guard !initiator, step == 1, let re, let rs = remoteStatic else { throw NoiseError.wrongTurn }
        var out = writeEphemeral()
        try mixDH(e, re)
        try mixDH(e, rs)
        mixPSK()
        out += try encryptAndHash(payload)
        step = 2
        return (out, split())
    }

    public mutating func readSecond(_ message: Data) throws -> (payload: Data, session: Session) {
        guard initiator, step == 1 else { throw NoiseError.wrongTurn }
        guard message.count >= 32 + 16 else { throw NoiseError.truncated }
        let m = Data(message)
        let ephemeral = try readEphemeral(m[0..<32])
        try mixDH(e, ephemeral)
        try mixDH(s, ephemeral)
        mixPSK()
        let payload = try decryptAndHash(m[32...])
        step = 2
        return (payload, split())
    }

    // MARK: Symmetric state

    private mutating func mixHash(_ data: Data) { h = Data(SHA256.hash(data: h + data)) }

    private mutating func mixKey(_ material: Data) {
        let out = Self.hkdf(ck, material, 2)
        ck = out[0]
        key = SymmetricKey(data: out[1])
        n = 0
    }

    private mutating func mixDH(_ a: PrivateKey, _ b: PublicKey) throws {
        // CryptoKit rejects low-order points by throwing here.
        mixKey(try a.sharedSecretFromKeyAgreement(with: b).withUnsafeBytes { Data($0) })
    }

    private mutating func mixPSK() {
        guard let psk else { return }
        let out = Self.hkdf(ck, psk, 3)
        ck = out[0]
        mixHash(out[1])
        key = SymmetricKey(data: out[2])
        n = 0
    }

    private mutating func writeEphemeral() -> Data {
        let pub = e.publicKey.rawRepresentation
        mixHash(pub)
        if psk != nil { mixKey(pub) }
        return pub
    }

    private mutating func readEphemeral(_ bytes: Data) throws -> PublicKey {
        let pub = try PublicKey(rawRepresentation: bytes)
        re = pub
        mixHash(pub.rawRepresentation)
        if psk != nil { mixKey(pub.rawRepresentation) }
        return pub
    }

    private mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        guard let key else { throw NoiseError.wrongTurn }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: noiseNonce(n), authenticating: h)
        n += 1
        let out = box.ciphertext + box.tag
        mixHash(out)
        return out
    }

    private mutating func decryptAndHash(_ message: Data) throws -> Data {
        guard let key else { throw NoiseError.wrongTurn }
        let plaintext = try openChaCha(message, key: key, counter: n, aad: h)
        n += 1
        mixHash(message)
        return plaintext
    }

    private func split() -> Session {
        let k = Self.hkdf(ck, Data(), 2).map { NoiseCipher(key: SymmetricKey(data: $0)) }
        return initiator ? Session(send: k[0], receive: k[1], handshakeHash: h)
                         : Session(send: k[1], receive: k[0], handshakeHash: h)
    }

    private static func hkdf(_ ck: Data, _ material: Data, _ count: Int) -> [Data] {
        let temp = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: material, using: SymmetricKey(data: ck)))
        var out: [Data] = []
        for i in 1...count {
            let input = (out.last ?? Data()) + Data([UInt8(i)])
            out.append(Data(HMAC<SHA256>.authenticationCode(for: input, using: temp)))
        }
        return out
    }
}
