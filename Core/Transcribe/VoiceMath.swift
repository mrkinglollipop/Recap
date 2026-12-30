import Foundation

/// Speaker-embedding arithmetic. Embeddings are stored L2-normalized as little-endian Float16
/// (512 bytes for WeSpeaker's 256 dimensions): cosine similarity loses nothing that matters.
enum VoiceMath {
    static func normalized(_ vector: [Float]) -> [Float]? {
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm.isFinite, norm > 1e-6 else { return nil }
        return vector.map { $0 / norm }
    }
    static func encode(_ vector: [Float]) -> Data {
        var data = Data(capacity: vector.count * 2)
        for value in vector {
            var bits = Float16(value).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }
    static func decode(_ data: Data) -> [Float] {
        stride(from: 0, to: data.count - 1, by: 2).map { offset in
            let bits = UInt16(data[data.startIndex + offset]) | UInt16(data[data.startIndex + offset + 1]) << 8
            return Float(Float16(bitPattern: bits))
        }
    }
    /// Cosine of two vectors (normalized inputs make this a dot product; it renormalizes anyway).
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for index in a.indices { dot += a[index] * b[index]; na += a[index] * a[index]; nb += b[index] * b[index] }
        guard na > 0, nb > 0 else { return -1 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }
    /// Weighted mean of normalized vectors, renormalized; nil when nothing has a vector.
    static func centroid(_ vectors: [(vector: [Float], weight: Float)]) -> [Float]? {
        guard let first = vectors.first?.vector else { return nil }
        var sum = [Float](repeating: 0, count: first.count)
        for (vector, weight) in vectors where vector.count == sum.count && weight > 0 {
            for index in sum.indices { sum[index] += vector[index] * weight }
        }
        return normalized(sum)
    }
    /// Mean RMS level in dBFS of 16-bit-range float samples (-100 for silence).
    static func loudness(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return -100 }
        let power = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        return power > 1e-10 ? max(-100, 10 * log10(power)) : -100
    }
}
