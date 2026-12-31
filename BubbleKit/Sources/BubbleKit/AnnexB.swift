import CoreMedia
import Foundation

/// Encoded video travels as Annex B, with parameter sets before each keyframe,
/// so that a keyframe is always enough to start decoding.
public enum AnnexB {
    static let startCode = Data([0, 0, 0, 1])

    /// From an encoder's output.
    public static func encode(_ sample: CMSampleBuffer, keyframe: Bool) -> Data? {
        guard let format = sample.formatDescription, let block = sample.dataBuffer,
              let avcc = try? block.dataBytes() else { return nil }
        var out = Data(capacity: avcc.count + 256)
        if keyframe {
            for set in parameterSets(format) { out += startCode; out += set }
        }
        var i = 0
        while i + 4 <= avcc.count {
            let n = avcc[avcc.startIndex + i..<avcc.startIndex + i + 4].reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, i + 4 + n <= avcc.count else { return nil }
            out += startCode
            out += avcc[avcc.startIndex + i + 4..<avcc.startIndex + i + 4 + n]
            i += 4 + n
        }
        return out
    }

    private static func parameterSets(_ f: CMFormatDescription) -> [Data] {
        let hevc = f.mediaSubType == .hevc
        var count = 0, out: [Data] = []
        func get(_ i: Int, _ p: UnsafeMutablePointer<UnsafePointer<UInt8>?>?, _ n: UnsafeMutablePointer<Int>?, _ c: UnsafeMutablePointer<Int>?) -> OSStatus {
            hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: p, parameterSetSizeOut: n, parameterSetCountOut: c, nalUnitHeaderLengthOut: nil)
                 : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: p, parameterSetSizeOut: n, parameterSetCountOut: c, nalUnitHeaderLengthOut: nil)
        }
        guard get(0, nil, nil, &count) == noErr else { return [] }
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?, n = 0
            if get(i, &p, &n, nil) == noErr, let p { out.append(Data(bytes: p, count: n)) }
        }
        return out
    }

    /// NAL units without their start codes (three or four bytes).
    static func units(_ d: Data) -> [Range<Int>] {
        d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var starts: [(code: Int, body: Int)] = [], i = 0
            while i + 2 < b.count {
                if b[i + 2] > 1 { i += 3 }
                else if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                    starts.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3))
                    i += 3
                } else { i += 1 }
            }
            return starts.indices.compactMap { k in
                let end = k + 1 < starts.count ? starts[k + 1].code : b.count
                return starts[k].body < end ? starts[k].body..<end : nil
            }
        }
    }
}

/// Turns received frames into sample buffers for the decoder.
struct SampleBuilder {
    private let hevc: Bool
    private var sets: [Data] = []
    private var format: CMVideoFormatDescription?

    init(codec: StreamRequest.Codec) { hevc = codec == .hevc }

    mutating func sample(_ frame: Data) -> CMSampleBuffer? {
        let frame = Data(frame)
        var newSets: [Data] = [], avcc = Data(capacity: frame.count + 16)
        for r in AnnexB.units(frame) {
            let type = hevc ? Int(frame[r.lowerBound] >> 1 & 0x3F) : Int(frame[r.lowerBound] & 0x1F)
            if hevc ? (32...34).contains(type) : (type == 7 || type == 8) { newSets.append(frame[r]) }
            else if hevc ? type < 32 : (1...5).contains(type) {
                withUnsafeBytes(of: UInt32(r.count).bigEndian) { avcc.append(contentsOf: $0) }
                avcc += frame[r]
            }
        }
        if !newSets.isEmpty, newSets != sets { sets = newSets; format = Self.describe(newSets, hevc: hevc) }
        guard let format, !avcc.isEmpty, let block = try? CMBlockBuffer(length: avcc.count),
              (try? avcc.withUnsafeBytes { try block.replaceDataBytes(with: $0) }) != nil,
              let sample = try? CMSampleBuffer(
                dataBuffer: block, formatDescription: format, numSamples: 1,
                sampleTimings: [CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClock.hostTimeClock.time, decodeTimeStamp: .invalid)],
                sampleSizes: [avcc.count]) else { return nil }
        return sample
    }

    private static func describe(_ sets: [Data], hevc: Bool) -> CMVideoFormatDescription? {
        let ns = sets.map { $0 as NSData }
        let pointers = ns.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }, sizes = ns.map(\.length)
        var out: CMVideoFormatDescription?
        withExtendedLifetime(ns) {
            _ = hevc
                ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ns.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
                : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: ns.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out)
        }
        return out
    }
}
