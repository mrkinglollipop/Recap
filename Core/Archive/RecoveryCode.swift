import CryptoKit
import Foundation

/// Errors carry no part of the code.
enum RecoveryCodeError: Error, Equatable {
    /// Not 60 symbols once spaces and hyphens are removed.
    case wrongLength
    /// A character outside Crockford base32 (after its aliases O→0, I and L→1).
    case invalidCharacter
    /// The 4 spare bits after the checksum are not zero: a typo in the last symbol.
    case nonZeroPadding
    /// The 4-byte checksum does not match: a typo.
    case checksumMismatch
    case unsupportedVersion
    case invalidKey
}

/// The printed master-key backup: version byte (1) ‖ 32-byte master key ‖ first 4 bytes of
/// SHA-256(version ‖ key), 37 bytes = 296 bits, written as 60 Crockford base32 symbols (300 bits, the last
/// 4 zero) in 12 groups of 5. Never described, mirrored or logged.
struct RecoveryCode: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let version: UInt8 = 1
    static let symbolCount = 60
    static let groupCount = 12
    static let groupLength = 5
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    /// The 32-byte master key the code carries.
    let keyData: Data

    init(masterKey keyData: Data) throws {
        guard keyData.count == ArchiveMasterKey.byteCount else { throw RecoveryCodeError.invalidKey }
        self.keyData = keyData
    }

    /// Accepts upper or lower case, spaces, hyphens and line breaks, and Crockford's aliases (O for 0, I or L for 1).
    init(parsing text: String) throws {
        let symbols = try Self.normalizedSymbols(text)
        guard symbols.count == Self.symbolCount else { throw RecoveryCodeError.wrongLength }
        let bytes = try Self.decode(symbols)
        let body = bytes.prefix(1 + ArchiveMasterKey.byteCount)
        guard ArchiveIdentity.constantTimeEqual(Data(bytes.suffix(4)), Self.checksum(body)) else {
            throw RecoveryCodeError.checksumMismatch
        }
        guard body.first == Self.version else { throw RecoveryCodeError.unsupportedVersion }
        keyData = Data(body.dropFirst())
    }

    var description: String { "Recovery code (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// The 12 groups of 5 upper-case symbols, for display and printing only.
    var groups: [String] {
        let symbols = Self.encode(Data([Self.version]) + keyData + Self.checksum(Data([Self.version]) + keyData))
        return stride(from: 0, to: Self.symbolCount, by: Self.groupLength).map {
            String(decoding: symbols[$0..<($0 + Self.groupLength)], as: UTF8.self)
        }
    }

    /// Groups joined by hyphens: the QR payload and the printed form. Hyphens and digits/upper-case letters
    /// are all in QR alphanumeric mode.
    var displayText: String { groups.joined(separator: "-") }

    /// Setup step 4: the person types the last two groups back. Compared in constant time.
    func confirms(lastTwoGroups typed: String) -> Bool {
        guard let symbols = try? Self.normalizedSymbols(typed), symbols.count == 2 * Self.groupLength else { return false }
        let expected = Data(groups.suffix(2).joined().utf8)
        return ArchiveIdentity.constantTimeEqual(Data(symbols), expected)
    }

    /// The master key this code carries, bound to the profile id from `meta/profile.rcp` or the Keychain.
    func masterKey(profileID: String, keyID: UInt8 = ArchiveMasterKey.currentKeyID) throws -> ArchiveMasterKey {
        try ArchiveMasterKey(keyData: keyData, profileID: profileID, keyID: keyID)
    }

    static func checksum(_ body: Data) -> Data { Data(SHA256.hash(data: body)).prefix(4) }

    /// Big-endian bit stream, 5 bits per symbol, zero-padded to a whole symbol.
    static func encode(_ bytes: Data) -> [UInt8] {
        var out: [UInt8] = []
        var accumulator: UInt32 = 0, bits = 0
        for byte in bytes {
            accumulator = accumulator << 8 | UInt32(byte); bits += 8
            while bits >= 5 { bits -= 5; out.append(alphabet[Int(accumulator >> UInt32(bits) & 31)]) }
            accumulator &= (1 << UInt32(bits)) - 1
        }
        if bits > 0 { out.append(alphabet[Int(accumulator << UInt32(5 - bits) & 31)]) }
        return out
    }

    /// 60 symbols → 37 bytes. The 4 bits after the last byte must be zero.
    private static func decode(_ symbols: [UInt8]) throws -> Data {
        var out = Data()
        var accumulator: UInt32 = 0, bits = 0
        for symbol in symbols {
            guard let value = alphabet.firstIndex(of: symbol) else { throw RecoveryCodeError.invalidCharacter }
            accumulator = accumulator << 5 | UInt32(value); bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8(truncatingIfNeeded: accumulator >> UInt32(bits))) }
            accumulator &= (1 << UInt32(bits)) - 1
        }
        guard bits == 4, accumulator == 0 else { throw RecoveryCodeError.nonZeroPadding }
        return out
    }

    /// Upper-cased canonical symbols with separators removed and aliases mapped.
    private static func normalizedSymbols(_ text: String) throws -> [UInt8] {
        var out: [UInt8] = []
        for scalar in text.unicodeScalars {
            if scalar == "-" || CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            guard scalar.isASCII else { throw RecoveryCodeError.invalidCharacter }
            var c = UInt8(scalar.value)
            if (97...122).contains(c) { c -= 32 }
            switch c {
            case UInt8(ascii: "O"): c = UInt8(ascii: "0")
            case UInt8(ascii: "I"), UInt8(ascii: "L"): c = UInt8(ascii: "1")
            default: break
            }
            guard alphabet.contains(c) else { throw RecoveryCodeError.invalidCharacter }
            out.append(c)
        }
        return out
    }
}
