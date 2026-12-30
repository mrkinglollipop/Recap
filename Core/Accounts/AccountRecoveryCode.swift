import CryptoKit
import Foundation

/// The 28-character recovery code (addendum 3.6): 128 random bits and a 12-bit check, as 7 groups of 4
/// Crockford base32 characters (`7KQ2-MX9P-…`). The code is not the key: it opens the server's wrap of the key.
///
/// The check is two Reed-Solomon check characters over GF(32) (10 bits) plus two bits that must be zero.
/// 26 characters carry the 128 bits (25 whole ones and the top 3 bits of the 26th). For any one wrong character the
/// two sums give its place exactly, so the group is always right. Two wrong characters are still caught (all but
/// about 1 in 4,096) but cannot be placed, so the answer then names no group. The format is
/// fixed byte for byte by the vectors in the tests.
///
/// Never described, mirrored or logged; nothing here persists it. Replaces A3's 60-character `RecoveryCode`, which
/// stays only until `ArchiveSetup` stops using it.
struct AccountRecoveryCode: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let byteCount = 16
    static let characterCount = 28
    static let groupLength = 4
    static let groupCount = 7
    private static let dataSymbols = 26
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    /// The 128 random bits: the secret. The text is only how a person carries them.
    let bytes: Data

    init(bytes: Data) throws {
        guard bytes.count == Self.byteCount else { throw AccountRecoveryError.invalidInput }
        self.bytes = bytes
    }

    static func generate() throws -> AccountRecoveryCode { try AccountRecoveryCode(bytes: ArchiveIdentity.randomBytes(byteCount)) }

    var description: String { "Recovery code (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// The 28 characters, no dashes.
    var characters: String { String(decoding: Self.toSymbols(bytes).map { Self.alphabet[$0] }, as: UTF8.self) }
    /// The 7 groups of 4, for display.
    var groups: [String] {
        let all = Array(characters)
        return stride(from: 0, to: Self.characterCount, by: Self.groupLength).map { String(all[$0..<($0 + Self.groupLength)]) }
    }
    /// `7KQ2-MX9P-…`: what Copy puts on the clipboard and Print or save writes.
    var text: String { groups.joined(separator: "-") }

    // MARK: Reading what a person typed

    enum ParseResult: Equatable {
        case ok(AccountRecoveryCode)
        /// Not 28 characters once spaces, dashes and invisible characters are removed.
        case length
        /// `group` is 1 to 7, the group to look at again; nil when the mistake cannot be placed.
        case character(group: Int)
        case checksum(group: Int?)
    }

    /// Upper case, with spaces, line breaks, every dash character and the invisible characters a password manager or a
    /// note can carry taken out, and O read as 0 and I or L as 1.
    static func clean(_ input: String) -> [Character] {
        var out: [Character] = []
        for scalar in input.uppercased().unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            switch scalar.value {
            case 0x2D, 0x2010...0x2015, 0x2212, 0x200B...0x200D, 0x2060, 0xFEFF, 0x00AD: continue
            default: break
            }
            switch scalar {
            case "O": out.append("0")
            case "I", "L": out.append("1")
            default: out.append(Character(scalar))
            }
        }
        return out
    }

    static func parse(_ input: String) -> ParseResult {
        let cleaned = clean(input)
        var symbols: [Int] = []
        for (index, character) in cleaned.enumerated() {
            guard let ascii = character.asciiValue, let value = alphabet.firstIndex(of: ascii) else {
                return .character(group: index / groupLength + 1)
            }
            symbols.append(value)
        }
        guard symbols.count == characterCount else { return .length }
        let (s0, s1) = syndromes(symbols)
        if s0 == 0 && s1 == 0 {
            guard symbols[dataSymbols - 1] & 3 == 0 else { return .checksum(group: nil) }
            return (try? AccountRecoveryCode(bytes: fromSymbols(symbols))).map(ParseResult.ok) ?? .checksum(group: nil)
        }
        // Exactly one wrong character leaves s0 = the size of the mistake and s1 = that times alpha^position.
        if s0 != 0 && s1 != 0 {
            let position = ((logTable[s1] - logTable[s0]) % 31 + 31) % 31
            let fixedLast = position == dataSymbols - 1 ? (symbols[position] ^ s0) & 3 : 0
            if position < characterCount && fixedLast == 0 { return .checksum(group: position / groupLength + 1) }
        }
        return .checksum(group: nil)
    }

    // MARK: GF(32), x^5 + x^2 + 1 (primitive: alpha = 2 has order 31)

    private static let tables: (exp: [Int], log: [Int]) = {
        var exp = [Int](repeating: 0, count: 31), log = [Int](repeating: 0, count: 32)
        var a = 1
        for i in 0..<31 {
            exp[i] = a; log[a] = i
            a <<= 1
            if a & 32 != 0 { a ^= 0b100101 }
        }
        return (exp, log)
    }()
    private static var expTable: [Int] { tables.exp }
    private static var logTable: [Int] { tables.log }
    private static func alpha(_ power: Int) -> Int { expTable[((power % 31) + 31) % 31] }
    private static func mul(_ a: Int, _ b: Int) -> Int { a == 0 || b == 0 ? 0 : alpha(logTable[a] + logTable[b]) }
    private static func div(_ a: Int, _ b: Int) -> Int { a == 0 ? 0 : alpha(logTable[a] - logTable[b]) }

    /// The two sums that are zero for a good code: the plain sum, and the sum weighted by position.
    private static func syndromes(_ symbols: [Int]) -> (Int, Int) {
        var s0 = 0, s1 = 0
        for (i, symbol) in symbols.enumerated() { s0 ^= symbol; s1 ^= mul(symbol, alpha(i)) }
        return (s0, s1)
    }

    private static func toSymbols(_ bytes: Data) -> [Int] {
        var data: [Int] = []
        var bits = 0, have = 0
        for byte in bytes {
            bits = (bits << 8) | Int(byte); have += 8
            while have >= 5 {
                data.append((bits >> (have - 5)) & 31)
                have -= 5
                bits &= (1 << have) - 1
            }
        }
        data.append(bits << 2) // the last 3 bits, then two zero bits
        let (s0, s1) = syndromes(data)
        // Solve p0 + p1 = s0 and p0*a^26 + p1*a^27 = s1 for the two check characters.
        let p1 = div(s1 ^ mul(s0, alpha(26)), mul(alpha(26), 1 ^ alpha(1)))
        return data + [s0 ^ p1, p1]
    }

    private static func fromSymbols(_ symbols: [Int]) -> Data {
        var out = Data()
        var bits = 0, have = 0
        for i in 0..<dataSymbols {
            let take = i == dataSymbols - 1 ? 3 : 5
            let value = i == dataSymbols - 1 ? symbols[i] >> 2 : symbols[i]
            bits = (bits << take) | value; have += take
            while have >= 8 {
                out.append(UInt8((bits >> (have - 8)) & 255))
                have -= 8
                bits &= (1 << have) - 1
            }
        }
        return out
    }
}

enum AccountRecoveryError: Error, Equatable {
    case invalidInput
    /// The wrong code, account, key id or code id, or a changed byte.
    case refused
}

/// The account key sealed under a recovery code, as the server stores it (`PUT /v1/me/recovery`).
///
/// Wrapping key = HKDF-SHA256(code bits, salt = UTF-8 of the account id, info `recap/v1/recovery-wrap`).
/// The wrap is a fresh 12-byte nonce ‖ AES-256-GCM(32-byte key) ‖ 16-byte tag, 60 bytes. The additional data binds
/// the account id, the key id and the code id, so a wrap filed under the wrong key or code fails to open rather
/// than opening the wrong thing. The code id is 16 random bytes and says nothing about the code.
enum AccountRecoveryWrap {
    static let byteCount = 12 + 32 + 16

    static func wrappingKey(_ code: AccountRecoveryCode, accountID: String) throws -> SymmetricKey {
        guard !accountID.isEmpty else { throw AccountRecoveryError.invalidInput }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: code.bytes), salt: Data(accountID.utf8),
                                      info: Data("recap/v1/recovery-wrap".utf8), outputByteCount: 32)
    }

    static func additionalData(accountID: String, keyID: String, codeID: String) -> Data {
        // Every field is checked hex or the server's UUID text, so no JSON escaping is needed.
        Data(#"["recap-recovery-wrap",1,"\#(accountID)","\#(keyID)","\#(codeID)"]"#.utf8)
    }

    static func seal(key: Data, code: AccountRecoveryCode, accountID: String, keyID: String, codeID: String) throws -> Data {
        guard key.count == ArchiveMasterKey.byteCount, isHexID(keyID), isHexID(codeID) else { throw AccountRecoveryError.invalidInput }
        let box = try AES.GCM.seal(key, using: wrappingKey(code, accountID: accountID),
                                   authenticating: additionalData(accountID: accountID, keyID: keyID, codeID: codeID))
        guard let combined = box.combined, combined.count == byteCount else { throw AccountRecoveryError.invalidInput }
        return combined
    }

    /// Throws `refused` for the wrong code, account, key id or code id, or any changed byte.
    static func open(_ wrap: Data, code: AccountRecoveryCode, accountID: String, keyID: String, codeID: String) throws -> Data {
        guard wrap.count == byteCount else { throw AccountRecoveryError.refused }
        do {
            let key = try AES.GCM.open(AES.GCM.SealedBox(combined: wrap), using: wrappingKey(code, accountID: accountID),
                                       authenticating: additionalData(accountID: accountID, keyID: keyID, codeID: codeID))
            guard key.count == ArchiveMasterKey.byteCount else { throw AccountRecoveryError.refused }
            return key
        } catch { throw AccountRecoveryError.refused }
    }

    static func newID() throws -> String { try ArchiveIdentity.randomBytes(16).map { String(format: "%02x", $0) }.joined() }

    static func isHexID(_ id: String) -> Bool { ArchiveIdentity.isValidProfileID(id) }
}

/// The older key sealed under the newer one (`PUT /v1/me/keys/links`, R144 (4)): a found old code opens both keys.
/// Link key = HKDF-SHA256(newer key, salt = UTF-8 of the account id, info `recap/v1/key-link`), the same 60-byte
/// layout as a wrap, with the account id and both key ids as additional data.
enum AccountKeyLink {
    private static func aad(accountID: String, older: String, newer: String) -> Data {
        Data(#"["recap-key-link",1,"\#(accountID)","\#(older)","\#(newer)"]"#.utf8)
    }
    private static func linkKey(_ newer: Data, accountID: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: newer), salt: Data(accountID.utf8),
                               info: Data("recap/v1/key-link".utf8), outputByteCount: 32)
    }
    static func seal(older: Data, olderID: String, newer: Data, newerID: String, accountID: String) throws -> Data {
        guard older.count == 32, newer.count == 32 else { throw AccountRecoveryError.invalidInput }
        let box = try AES.GCM.seal(older, using: linkKey(newer, accountID: accountID),
                                   authenticating: aad(accountID: accountID, older: olderID, newer: newerID))
        guard let combined = box.combined else { throw AccountRecoveryError.invalidInput }
        return combined
    }
    static func open(_ link: Data, olderID: String, newer: Data, newerID: String, accountID: String) throws -> Data {
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: link), using: linkKey(newer, accountID: accountID),
                                    authenticating: aad(accountID: accountID, older: olderID, newer: newerID))
        } catch { throw AccountRecoveryError.refused }
    }
}

/// `meta/keycheck-<n>.rcp`: the key check for key n after a Start fresh (addendum 3.8). `meta/profile.rcp` is add-only
/// and holds key 1's check, so a later key's goes here, in the same plaintext form (profile id, ordinal, 16-byte check).
enum AccountKeyCheck {
    static func objectKey(ordinal: Int) -> String { ordinal <= 1 ? ArchiveProfileRecord.objectKey : "meta/keycheck-\(ordinal).rcp" }

    /// True only when the record names this profile id and ordinal and its check matches `key`, compared in constant time.
    static func passes(key: Data, ordinal: Int, record: ArchiveProfileRecord) -> Bool {
        guard let keyID = UInt8(exactly: ordinal), record.keyID == keyID,
              let master = try? ArchiveMasterKey(keyData: key, profileID: record.profileID, keyID: keyID) else { return false }
        return record.isProven(by: master)
    }
}
