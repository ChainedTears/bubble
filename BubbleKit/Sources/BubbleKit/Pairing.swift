import CryptoKit
import Foundation

public enum ComputerSystem: String, Codable, CaseIterable, Identifiable, Sendable {
    case mac, linux
    public var id: Self { self }
    public var label: String { self == .mac ? "macOS" : "Linux" }
}

/// What a host's QR code holds: enough to find it, recognize it, and prove to
/// it that this phone saw the code.
public struct PairingInvite: Equatable, Sendable {
    public var name: String
    public var system: String
    public var addresses: [String]
    public var port: UInt16
    public var hostKey: Data
    public var secret: Data
    /// The same invitation for typing; only the host knows it.
    public var typed: String? = nil

    public init(name: String, system: String, addresses: [String], port: UInt16, hostKey: Data, secret: Data) {
        self.name = name; self.system = system; self.addresses = addresses
        self.port = port; self.hostKey = hostKey; self.secret = secret
    }

    public var url: URL {
        var c = URLComponents()
        c.scheme = "bubble"
        c.host = "pair"
        c.queryItems = [
            .init(name: "n", value: name), .init(name: "s", value: system),
            .init(name: "a", value: addresses.joined(separator: ",")), .init(name: "p", value: String(port)),
            .init(name: "k", value: hostKey.base64URL), .init(name: "x", value: secret.base64URL),
        ]
        return c.url!
    }

    public init?(url: URL) {
        guard url.scheme == "bubble", url.host() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard let name = value("n"), !name.isEmpty, name.count <= 100, let system = value("s"),
              let addresses = value("a")?.split(separator: ",").map(String.init), !addresses.isEmpty,
              let port = value("p").flatMap(UInt16.init),
              let key = value("k").flatMap(Data.init(base64URL:)), key.count == 32,
              let secret = value("x").flatMap(Data.init(base64URL:)), secret.count == 32 else { return nil }
        self.init(name: name, system: system, addresses: addresses, port: port, hostKey: key, secret: secret)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64URL s: String) {
        let t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
    }
    static func random(_ count: Int) -> Data {
        SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }
}
