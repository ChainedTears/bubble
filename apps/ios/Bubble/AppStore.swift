import BubbleKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

struct Host: Identifiable, Codable, Hashable {
    typealias System = ComputerSystem
    var id = UUID()
    var name: String
    var system: System
    /// Tried together; the first to answer wins. Usually a LAN name and a Tailscale name.
    var addresses: [String]
    var port: UInt16? = nil
    /// Set by pairing; proves that the computer is the one that was paired.
    var key: Data? = nil
    /// Keys kept on the screen; nil until they are changed.
    var keys: [PlacedKey]? = nil
    var placedKeys: [PlacedKey] { keys ?? PlacedKey.defaults(system) }
    /// Its own picture and trackpad; nil follows the app's.
    var settings: StreamSettings? = nil
    static let defaultPort: UInt16 = 47600
}

struct StreamSettings: Codable, Hashable {
    enum Resolution: Codable, Hashable {
        case matchScreen
        case fixed(width: Int, height: Int)
    }
    enum Codec: String, Codable, CaseIterable { case hevc = "HEVC", h264 = "H.264" }

    var resolution = Resolution.matchScreen
    /// How large things look on the remote desktop.
    var scale = 2.0
    var frameRate = 120
    var megabits = 40.0
    var codec = Codec.hevc
    var trackpad = TrackpadEngine.Settings()
    var playSound = true
    var shareClipboard = true

    init() {}
    /// Whatever an older version didn't save keeps its default.
    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ v: inout T) { if let x = try? c.decodeIfPresent(T.self, forKey: k) { v = x } }
        get(.resolution, &resolution); get(.scale, &scale); get(.frameRate, &frameRate); get(.megabits, &megabits); get(.codec, &codec)
        get(.trackpad, &trackpad); get(.playSound, &playSound); get(.shareClipboard, &shareClipboard)
    }

    static let fixedSizes: [Resolution] = [
        .fixed(width: 1920, height: 1080), .fixed(width: 2560, height: 1440), .fixed(width: 3840, height: 2160),
    ]
}

@MainActor @Observable
final class AppStore {
    enum Reachability { case checking, ready, offline }

    var hosts: [Host] { didSet { save(hosts, "hosts") } }
    var settings: StreamSettings { didSet { save(settings, "settings") } }
    private(set) var reachability: [Host.ID: Reachability] = [:]
    /// One-time secrets built into this copy of the app, by computer key.
    @ObservationIgnored private(set) var builtIn: [Data: Data] = [:]

    init() {
        hosts = Self.load("hosts") ?? []
        settings = Self.load("settings") ?? StreamSettings()
        addBuiltIn()
    }

    /// Computers this copy was built for need no code. Each is added once, so
    /// one that was removed stays removed.
    private func addBuiltIn() {
        guard let f = Bundle.main.url(forResource: "computers", withExtension: "txt"), let text = try? String(contentsOf: f, encoding: .utf8) else { return }
        var seen: [Data] = Self.load("builtInSeen") ?? []
        for i in text.split(separator: "\n").compactMap({ URL(string: String($0)).flatMap(PairingInvite.init(url:)) }) {
            builtIn[i.hostKey] = i.secret
            if !seen.contains(i.hostKey) { seen.append(i.hostKey); let h = paired(i); reachability[h.id] = nil }
        }
        save(seen, "builtInSeen")
    }

    /// Remembers a newly paired computer. An entry of the same kind that was
    /// never paired is the same computer, so it is filled in, not doubled. So
    /// is one at the same address with an old key: Bubble was reinstalled there.
    func paired(_ i: PairingInvite) -> Host {
        let system: Host.System = i.system == "mac" ? .mac : .linux
        var h = hosts.first { $0.key == i.hostKey }
            ?? hosts.first { $0.key != nil && $0.port == i.port && !Set($0.addresses).isDisjoint(with: i.addresses) }
            ?? hosts.first { $0.key == nil && $0.system == system }
            ?? Host(name: i.name, system: system, addresses: [])
        h.addresses = i.addresses + h.addresses.filter { !i.addresses.contains($0) }
        h.port = i.port
        h.key = i.hostKey
        if let n = hosts.firstIndex(where: { $0.id == h.id }) { hosts[n] = h } else { hosts.append(h) }
        reachability[h.id] = .ready
        return h
    }

    /// Uses up a code. From then on this phone can always connect.
    @discardableResult func add(_ i: PairingInvite) async throws -> Host {
        try await ClientSession.pair(with: i, identity: Identity.key, name: UIDevice.current.name)
        return withAnimation(.bouncy) { paired(i) }
    }

    /// What applies to this computer.
    func settings(for key: Data?) -> StreamSettings { host(named: key)?.settings ?? settings }

    func host(named key: Data?) -> Host? { hosts.first { $0.key != nil && $0.key == key } }
    func setKeys(_ keys: [PlacedKey], for key: Data?) {
        if let i = hosts.firstIndex(where: { $0.key != nil && $0.key == key }) { hosts[i].keys = keys }
    }

    func refresh() async {
        for h in hosts where reachability[h.id] == nil { reachability[h.id] = .checking }
        await withTaskGroup(of: (Host.ID, Bool).self) { group in
            for host in hosts { group.addTask { (host.id, await ClientSession.answers(host.addresses, port: host.port ?? Host.defaultPort)) } }
            for await (id, up) in group { reachability[id] = up ? .ready : .offline }
        }
    }

    private func save(_ value: some Encodable, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
    private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

/// This phone's long-term key. Kept in the keychain, on this device only.
enum Identity {
    static let key: Curve25519.KeyAgreement.PrivateKey = {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "bubble", kSecAttrAccount: "identity"]
        var found: CFTypeRef?
        if SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess,
           let d = found as? Data, let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: d) { return k }
        let k = Curve25519.KeyAgreement.PrivateKey()
        SecItemAdd(query.merging([
            kSecValueData: k.rawRepresentation, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        return k
    }()
}
