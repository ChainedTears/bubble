import CommonCrypto
import CryptoKit
import Foundation

/// The code under the QR code, for a computer without a camera: where the host
/// is, on the local network and on Tailscale, and a secret that works once.
///
/// 100 bits as 20 letters and digits: has-local u1 | has-Tailscale u1 |
/// local IPv4 u32 | Tailscale IPv4 without its fixed 100.64/10 u22 |
/// secret u40 | check u4. The port is always the usual one.
public struct TypedCode: Equatable, Sendable {
    public let local: UInt32?, tailscale: UInt32?
    let secret: UInt64
    private static let letters = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    init(local: UInt32?, tailscale: UInt32?, secret: UInt64) {
        self.local = local; self.tailscale = tailscale; self.secret = secret & 0xFF_FFFF_FFFF
    }

    /// Nil if none of the addresses fits, as with a name or IPv6 alone.
    public init?(addresses: [String]) {
        let all = addresses.compactMap(Self.number), far = all.first(where: Self.isTailscale), near = all.first { !Self.isTailscale($0) }
        guard near != nil || far != nil else { return nil }
        self.init(local: near, tailscale: far, secret: Data.random(8).reduce(0) { $0 << 8 | UInt64($1) })
    }

    static func isTailscale(_ a: UInt32) -> Bool { a >> 22 == 0x6440_0000 >> 22 }
    static func number(_ s: String) -> UInt32? {
        let p = s.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard p.count == 4, !p.contains(nil) else { return nil }
        return p.reduce(0) { $0 << 8 | UInt32($1!) }
    }
    static func text(_ a: UInt32) -> String { [24, 16, 8, 0].map { String(a >> $0 & 255) }.joined(separator: ".") }

    public var addresses: [String] { [local, tailscale].compactMap { $0.map(Self.text) } }

    /// What has been typed so far, in capitals and groups of five.
    public static func neat(_ typed: String) -> String {
        let c = Array(typed.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(20))
        return stride(from: 0, to: c.count, by: 5).map { String(c[$0..<min($0 + 5, c.count)]) }.joined(separator: "-")
    }

    /// Everything but the check, as 12 bytes.
    private var body: Data {
        let head = UInt64(local == nil ? 0 : 1) << 63 | UInt64(tailscale == nil ? 0 : 1) << 62
            | UInt64(local ?? 0) << 30 | UInt64((tailscale ?? 0) & 0x3F_FFFF) << 8 | secret >> 32
        return Data((0..<8).map { UInt8(truncatingIfNeeded: head >> (56 - 8 * $0)) } + (0..<4).map { UInt8(truncatingIfNeeded: secret >> (24 - 8 * $0)) })
    }
    private static func check(_ b: Data) -> UInt8 { Data(SHA256.hash(data: b))[0] >> 4 }

    /// In groups of five, as it is shown.
    public var text: String {
        let b = body, bits = b + [Self.check(b) << 4]
        var out = "", held = 0, n = 0
        for byte in bits {
            held = held << 8 | Int(byte); n += 8
            while n >= 5, out.count < 23 {
                if out.count % 6 == 5 { out.append("-") }
                out.append(Self.letters[held >> (n - 5) & 31]); n -= 5
            }
            held &= 0xFFF
        }
        return out
    }

    /// Forgiving about case, spaces, dashes, and letters that look like digits.
    public init?(_ typed: String) {
        let clean = typed.uppercased().filter { !$0.isWhitespace && $0 != "-" }.map { ["O": "0", "I": "1", "L": "1"][$0] ?? $0 }
        guard clean.count == 20 else { return nil }
        var bytes = Data(), held = 0, n = 0
        for c in clean {
            guard let v = Self.letters.firstIndex(of: c) else { return nil }
            held = held << 5 | v; n += 5
            if n >= 8 { bytes.append(UInt8(held >> (n - 8) & 255)); n -= 8; held &= 0xFFF }
        }
        let body = bytes.prefix(12)
        guard UInt8(held & 15) == Self.check(body) else { return nil }
        let head = body.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }, tail = body.suffix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard head >> 62 != 0 else { return nil }
        self.init(local: head >> 63 == 1 ? UInt32(truncatingIfNeeded: head >> 30) : nil,
                  tailscale: head >> 62 & 1 == 1 ? 0x6440_0000 | UInt32(head >> 8 & 0x3F_FFFF) : nil, secret: (head & 255) << 32 | tail)
    }

    /// What pairing proves knowledge of. Slow on purpose, so that nobody in
    /// between can try every code during the minutes it works.
    var key: Data {
        let password = [UInt8](body), salt = [UInt8]("bubble typed code 1".utf8)
        var out = [UInt8](repeating: 0, count: 32)
        password.withUnsafeBytes { p in
            _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.bindMemory(to: CChar.self).baseAddress, password.count, salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 200_000, &out, out.count)
        }
        return Data(out)
    }
}

/// What a host showing a code says about itself. It proves nothing: only the
/// handshake that follows does, since it needs the code on both sides.
struct Introduction: Codable { var name: String, system: String, key: Data }
