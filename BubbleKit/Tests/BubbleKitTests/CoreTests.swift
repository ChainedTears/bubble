import CryptoKit
import Foundation
import Testing
@testable import BubbleKit

typealias Key = Curve25519.KeyAgreement.PrivateKey

@Suite struct NoiseTests {
    let prologue = Data("bubble/1".utf8)

    @Test(arguments: [nil, Data(repeating: 7, count: 32)] as [Data?])
    func handshakeAndTransport(psk: Data?) throws {
        let phone = Key(), host = Key()
        var c = try NoiseHandshake.client(identity: phone, host: host.publicKey, prologue: prologue, psk: psk)
        var h = try NoiseHandshake.host(identity: host, prologue: prologue, psk: psk)
        #expect(try h.readFirst(c.writeFirst(Data("hi".utf8))) == Data("hi".utf8))
        #expect(h.remoteStatic?.rawRepresentation == phone.publicKey.rawRepresentation)
        let (m2, hostSession) = try h.writeSecond(Data("yo".utf8))
        let (reply, clientSession) = try c.readSecond(m2)
        #expect(reply == Data("yo".utf8))
        #expect(hostSession.handshakeHash == clientSession.handshakeHash)
        var (hs, cs) = (hostSession, clientSession)
        for i in 0..<3 {
            #expect(try hs.receive.open(cs.send.seal(Data([UInt8(i)]))) == Data([UInt8(i)]))
            #expect(try cs.receive.open(hs.send.seal(Data([UInt8(i)]))) == Data([UInt8(i)]))
        }
    }

    @Test func wrongPairingSecretFails() throws {
        let host = Key()
        var c = try NoiseHandshake.client(identity: Key(), host: host.publicKey, prologue: prologue, psk: Data(repeating: 1, count: 32))
        var h = try NoiseHandshake.host(identity: host, prologue: prologue, psk: Data(repeating: 2, count: 32))
        _ = try h.readFirst(c.writeFirst(Data()))
        let (m2, _) = try h.writeSecond(Data())
        #expect(throws: (any Error).self) { try c.readSecond(m2) }
    }

    @Test func impostorHostFails() throws {
        var c = try NoiseHandshake.client(identity: Key(), host: Key().publicKey, prologue: prologue)
        var h = try NoiseHandshake.host(identity: Key(), prologue: prologue)
        let m1 = try c.writeFirst(Data())
        #expect(throws: (any Error).self) { try h.readFirst(m1) }
    }
}

@Suite struct MediaTests {
    let master = Data(repeating: 9, count: 32)

    @Test func reorderingReplayAndTampering() throws {
        var s = MediaSealer(session: 5, master: master, direction: .hostToClient)
        var o = MediaOpener(session: 5, master: master, direction: .hostToClient)
        let p = try (0..<3000).map { try s.seal(Data([UInt8($0 % 256)])) }
        #expect(try o.open(p[1]) == Data([1]))
        #expect(try o.open(p[0]) == Data([0]))
        #expect(throws: MediaError.replayed) { try o.open(p[0]) }
        var bad = p[2]; bad[12] ^= 1
        #expect(throws: (any Error).self) { try o.open(bad) }
        #expect(try o.open(p[2]) == Data([2]))
        #expect(try o.open(p[2999]) == Data([UInt8(2999 % 256)]))
        #expect(throws: MediaError.replayed) { try o.open(p[3]) } // too old
        #expect(try o.open(p[2500]) == Data([UInt8(2500 % 256)]))
        #expect(throws: MediaError.replayed) { try o.open(p[2500]) }
    }

    @Test func directionsUseDifferentKeys() throws {
        var s = MediaSealer(session: 5, master: master, direction: .hostToClient)
        var o = MediaOpener(session: 5, master: master, direction: .clientToHost)
        let p = try s.seal(Data([1]))
        #expect(throws: (any Error).self) { try o.open(p) }
    }

    @Test func forgedCounterDoesNotMoveWindow() throws {
        var s = MediaSealer(session: 5, master: master, direction: .hostToClient)
        var o = MediaOpener(session: 5, master: master, direction: .hostToClient)
        let p = try s.seal(Data([1]))
        var forged = p; forged[11] = 0xFF
        #expect(throws: (any Error).self) { try o.open(forged) }
        #expect(try o.open(p) == Data([1]))
    }
}

@Suite struct ReedSolomonTests {
    @Test func everyLossPatternOfSmallCode() {
        let k = 5, m = 3
        let data = (0..<k).map { i in (0..<17).map { UInt8(truncatingIfNeeded: i * 31 + $0 * 7) } }
        let all = data + ReedSolomon.parity(for: data, count: m)
        for mask in 0..<(1 << (k + m)) {
            let shards = all.indices.map { mask >> $0 & 1 == 1 ? nil : all[$0] }
            let result = ReedSolomon.recover(shards, dataCount: k)
            if mask.nonzeroBitCount <= m { #expect(result == data) } else if mask & 31 != 0 { #expect(result == nil) }
        }
    }

    @Test func largestBlock() {
        let data = (0..<215).map { _ in (0..<1200).map { _ in UInt8.random(in: 0...255) } }
        var shards: [[UInt8]?] = data + ReedSolomon.parity(for: data, count: 40)
        for i in (0..<255).shuffled().prefix(40) { shards[i] = nil }
        #expect(ReedSolomon.recover(shards, dataCount: 215) == data)
    }
}
