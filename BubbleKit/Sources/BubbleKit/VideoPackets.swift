import Foundation

/// Video payload header, 20 bytes, inside the encrypted datagram:
/// kind u8 = 1 | flags u8 (1 = keyframe) | frame u32 | block u8 | blocks u8 |
/// shard u8 | data u8 | parity u8 | 0 u8 | frameLength u32 | captureMs u32
///
/// A frame is cut into N equal shards (the last zero-padded), spread over
/// blocks as evenly as possible with earlier blocks taking the remainder.
public enum VideoPacket {
    public static let kind: UInt8 = 1
    static let header = 20
    /// Fits a 1280-byte MTU (Tailscale, minimum IPv6) after IPv6, UDP and encryption.
    static let maxShard = 1280 - 40 - 8 - MediaSealer.overhead - header
    static let maxDataShards = 180
    static let maxFrame = 8 << 20

    static func shardCount(_ length: Int) -> Int { max(1, (length + maxShard - 1) / maxShard) }
    static func shardSize(_ length: Int) -> Int {
        let n = shardCount(length)
        return max(1, (length + n - 1) / n)
    }
    static func blockCount(_ length: Int) -> Int { (shardCount(length) + maxDataShards - 1) / maxDataShards }
    static func dataShards(_ length: Int, block: Int) -> Int {
        let n = shardCount(length), b = blockCount(length)
        return n / b + (block < n % b ? 1 : 0)
    }

    /// `redundancy` is parity as a fraction of data; at least one parity shard
    /// is sent per block unless it is zero.
    public static func split(
        _ frame: Data, id: UInt32, keyframe: Bool, captureMs: UInt32, redundancy: Double, kind: UInt8 = kind
    ) -> [Data] {
        precondition(!frame.isEmpty && frame.count <= maxFrame)
        let bytes = [UInt8](frame), size = shardSize(bytes.count), blocks = blockCount(bytes.count)
        var out: [Data] = [], offset = 0
        for block in 0..<blocks {
            let k = dataShards(bytes.count, block: block)
            let data = (0..<k).map { _ -> [UInt8] in
                let start = min(offset, bytes.count), end = min(offset + size, bytes.count)
                offset += size
                return bytes[start..<end] + [UInt8](repeating: 0, count: size - (end - start))
            }
            let m = redundancy <= 0 ? 0
                : min(ReedSolomon.maxShards - k, max(1, Int((Double(k) * redundancy).rounded(.up))))
            for (i, shard) in (data + ReedSolomon.parity(for: data, count: m)).enumerated() {
                var p = Data(capacity: header + size)
                p.append(contentsOf: [kind, keyframe ? 1 : 0])
                p.appendLE(id)
                p.append(contentsOf: [UInt8(block), UInt8(blocks), UInt8(i), UInt8(k), UInt8(m), 0])
                p.appendLE(UInt32(bytes.count))
                p.appendLE(captureMs)
                p.append(contentsOf: shard)
                out.append(p)
            }
        }
        return out
    }
}

public struct VideoFrame: Equatable, Sendable {
    public let id: UInt32
    public let keyframe: Bool
    public let captureMs: UInt32
    public let data: Data
}

/// Rebuilds frames and hands them over in decode order. After an unrecoverable
/// loss it outputs nothing until the next keyframe, because decoding past a
/// gap shows corruption.
public struct VideoAssembler {
    /// A missing frame is given up once a frame this many newer is complete.
    static let patience: UInt32 = 2
    static let maxPending = 32

    private struct Block {
        var shards: [[UInt8]?]
        var received = 0
        var data: [[UInt8]]?
    }
    private struct Pending {
        let length: Int, keyframe: Bool, captureMs: UInt32
        var blocks: [Block?]
        var complete: Bool { blocks.allSatisfy { $0?.data != nil } }
    }

    private var pending: [UInt32: Pending] = [:]
    private var next: UInt32?
    /// True while waiting for a keyframe. The client should keep requesting
    /// one, at a limited rate, for as long as this is set.
    public private(set) var needsKeyframe = true

    private let kind: UInt8
    /// The phone's camera arrives in the same way as the screen, under another kind.
    init(kind: UInt8 = VideoPacket.kind) { self.kind = kind }
    public init() { self.init(kind: VideoPacket.kind) }
    public static var camera: Self { Self(kind: MediaPayload.cameraKind) }

    public mutating func receive(_ p: Data) -> [VideoFrame] {
        guard p.count > VideoPacket.header, let id: UInt32 = p.readLE(at: 2),
              let length32: UInt32 = p.readLE(at: 12), let capture: UInt32 = p.readLE(at: 16) else { return [] }
        let b = [UInt8](p), length = Int(length32)
        let block = Int(b[6]), blocks = Int(b[7]), shard = Int(b[8]), k = Int(b[9]), m = Int(b[10])
        guard b[0] == kind, length > 0, length <= VideoPacket.maxFrame,
              blocks == VideoPacket.blockCount(length), block < blocks,
              k == VideoPacket.dataShards(length, block: block), k + m <= ReedSolomon.maxShards, shard < k + m,
              b.count - VideoPacket.header == VideoPacket.shardSize(length) else { return [] }
        if let next, id < next { return [] }

        let keyframe = b[1] & 1 == 1
        var frame = pending[id] ?? Pending(
            length: length, keyframe: keyframe, captureMs: capture, blocks: Array(repeating: nil, count: blocks))
        guard frame.length == length, frame.keyframe == keyframe else { return [] }
        var entry = frame.blocks[block] ?? Block(shards: Array(repeating: nil, count: k + m))
        guard entry.data == nil, entry.shards.count == k + m, entry.shards[shard] == nil else { return [] }
        entry.shards[shard] = Array(b[VideoPacket.header...])
        entry.received += 1
        if entry.received >= k {
            entry.data = ReedSolomon.recover(entry.shards, dataCount: k)
            entry.shards = []
        }
        frame.blocks[block] = entry
        pending[id] = frame
        if pending.count > Self.maxPending, let oldest = pending.keys.min() { pending[oldest] = nil }
        return frame.complete ? drain() : []
    }

    private mutating func drain() -> [VideoFrame] {
        var out: [VideoFrame] = []
        while true {
            if !needsKeyframe, let n = next, let frame = pending[n], frame.complete {
                out.append(take(n))
                continue
            }
            // A complete keyframe resumes at once; there is no reason to wait for older frames.
            let complete = pending.filter { $0.value.complete }
            if let key = complete.filter({ $0.value.keyframe }).keys.max() {
                out.append(take(key))
                needsKeyframe = false
                continue
            }
            if !needsKeyframe, let n = next, let newest = complete.keys.max(), newest >= n + Self.patience {
                needsKeyframe = true
            }
            if needsKeyframe { for id in complete.keys { pending[id] = nil } }
            return out
        }
    }

    private mutating func take(_ id: UInt32) -> VideoFrame {
        let f = pending[id]!
        next = id + 1
        pending = pending.filter { $0.key > id }
        var data = Data(capacity: f.length + VideoPacket.maxShard)
        for block in f.blocks { for shard in block!.data! { data.append(contentsOf: shard) } }
        return VideoFrame(id: id, keyframe: f.keyframe, captureMs: f.captureMs, data: data.prefix(f.length))
    }
}
