import Foundation

enum WireError: Error, Equatable {
    case invalidLength, invalidValue, unknownOpcode(UInt8), truncated, unsupportedVersion
}

extension Data {
    func integer<T: FixedWidthInteger>(at offset: Int, as: T.Type = T.self, bigEndian: Bool = false) throws -> T {
        let count = MemoryLayout<T>.size
        guard offset >= 0, offset <= self.count, count <= self.count - offset else { throw WireError.truncated }
        var result: T = 0
        for i in 0..<count {
            let shift = (bigEndian ? count - 1 - i : i) * 8
            result |= T(truncatingIfNeeded: self[startIndex + offset + i]) << shift
        }
        return result
    }
    mutating func appendInteger<T: FixedWidthInteger>(_ value: T, bigEndian: Bool = false) {
        for i in 0..<MemoryLayout<T>.size {
            let shift = (bigEndian ? MemoryLayout<T>.size - 1 - i : i) * 8
            append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
    func byte(_ offset: Int) -> UInt8 { self[startIndex + offset] }
}
