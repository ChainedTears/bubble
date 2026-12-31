import Foundation

/// Systematic erasure code over GF(2^8), polynomial 0x11D, with a Cauchy
/// parity matrix: coefficient(parity i, data j) = 1 / ((k + i) xor j).
/// Any k of the k + m shards recover the data.
public enum ReedSolomon {
    public static let maxShards = 255

    private static let tables: (exp: [UInt8], log: [Int]) = {
        var exp = [UInt8](repeating: 0, count: 510), log = [Int](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x); exp[i + 255] = UInt8(x); log[x] = i
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11D }
        }
        return (exp, log)
    }()

    static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        a == 0 || b == 0 ? 0 : tables.exp[tables.log[Int(a)] + tables.log[Int(b)]]
    }

    static func inverse(_ a: UInt8) -> UInt8 { tables.exp[255 - tables.log[Int(a)]] }

    private static func coefficient(_ parity: Int, _ data: Int, k: Int) -> UInt8 {
        inverse(UInt8((k + parity) ^ data))
    }

    /// out ^= c * input
    private static func addScaled(_ out: inout [UInt8], _ input: [UInt8], _ c: UInt8) {
        guard c != 0 else { return }
        let row = (0..<256).map { mul(c, UInt8($0)) }
        row.withUnsafeBufferPointer { row in
            input.withUnsafeBufferPointer { input in
                out.withUnsafeMutableBufferPointer { out in
                    for i in 0..<out.count { out[i] ^= row[Int(input[i])] }
                }
            }
        }
    }

    /// All data shards must have the same length.
    public static func parity(for data: [[UInt8]], count m: Int) -> [[UInt8]] {
        precondition(!data.isEmpty && data.count + m <= maxShards)
        return (0..<m).map { i in
            var out = [UInt8](repeating: 0, count: data[0].count)
            for (j, shard) in data.enumerated() { addScaled(&out, shard, coefficient(i, j, k: data.count)) }
            return out
        }
    }

    /// `shards` holds k data shards then the parity shards, nil where lost.
    /// Returns the k data shards, or nil if too few arrived.
    public static func recover(_ shards: [[UInt8]?], dataCount k: Int) -> [[UInt8]]? {
        guard k > 0, shards.count >= k, shards.count <= maxShards else { return nil }
        let missing = (0..<k).filter { shards[$0] == nil }
        if missing.isEmpty { return shards[0..<k].map { $0! } }
        let rows = (0..<(shards.count - k)).filter { shards[k + $0] != nil }.prefix(missing.count)
        guard rows.count == missing.count else { return nil }

        // Remove the known data's contribution, leaving equations in the missing shards.
        var rhs = rows.map { shards[k + $0]! }
        var matrix = rows.map { r in missing.map { coefficient(r, $0, k: k) } }
        for (e, r) in rows.enumerated() {
            for j in 0..<k { if let d = shards[j] { addScaled(&rhs[e], d, coefficient(r, j, k: k)) } }
        }
        // Gauss-Jordan. Every square submatrix of a Cauchy matrix is invertible.
        let n = missing.count
        for col in 0..<n {
            guard let pivot = (col..<n).first(where: { matrix[$0][col] != 0 }) else { return nil }
            matrix.swapAt(col, pivot); rhs.swapAt(col, pivot)
            let inv = inverse(matrix[col][col])
            matrix[col] = matrix[col].map { mul($0, inv) }
            rhs[col] = rhs[col].map { mul($0, inv) }
            for row in 0..<n where row != col && matrix[row][col] != 0 {
                let f = matrix[row][col]
                addScaled(&matrix[row], matrix[col], f)
                addScaled(&rhs[row], rhs[col], f)
            }
        }
        var out = shards
        for (i, j) in missing.enumerated() { out[j] = rhs[i] }
        return out[0..<k].map { $0! }
    }
}
