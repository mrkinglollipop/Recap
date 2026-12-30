import CryptoKit
import Foundation
import Security

/// Errors carry no key, plaintext, ciphertext or object name.
enum ArchiveCryptoError: Error, Equatable {
    case invalidMasterKey, invalidProfileID, invalidObjectKey
    /// Bad magic, chunk size, reserved bytes or an impossible plaintext size.
    case malformedHeader
    /// The header names a key id this master key is not.
    case wrongKeyID
    /// A sealer was fed more or fewer bytes than it declared.
    case sizeMismatch
    /// The object ends before its last chunk.
    case truncated
    /// Bytes follow the last chunk.
    case trailingData
    /// A chunk tag did not check: tampering, reordering, another object's chunk, the wrong key or the wrong object key.
    case authenticationFailed
    case invalidProfileRecord
    case randomUnavailable
    /// A sealer or opener that already threw is never used again.
    case unusable
}

/// The 32-byte master key bound to its profile id (the HKDF salt) and key id (the header byte).
/// Never described, mirrored or logged.
struct ArchiveMasterKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let byteCount = 32
    static let currentKeyID: UInt8 = 1
    let profileID: String
    let keyID: UInt8
    private let key: SymmetricKey

    init(keyData: Data, profileID: String, keyID: UInt8 = ArchiveMasterKey.currentKeyID) throws {
        guard keyData.count == Self.byteCount else { throw ArchiveCryptoError.invalidMasterKey }
        guard ArchiveIdentity.isValidProfileID(profileID) else { throw ArchiveCryptoError.invalidProfileID }
        self.key = SymmetricKey(data: keyData)
        self.profileID = profileID
        self.keyID = keyID
    }

    var description: String { "Archive master key (redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// HKDF-SHA256(master, salt = UTF-8 of the lowercase 32-hex profile id, info), 32 bytes.
    private func subkey(info: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(profileID.utf8), info: info, outputByteCount: 32)
    }

    /// Per-object key: info = "recap/v1/obj/" + object key, so a renamed object cannot be opened.
    func objectCipherKey(for objectKey: String) throws -> SymmetricKey {
        try ArchiveIdentity.validateObjectKey(objectKey)
        return subkey(info: Data(("recap/v1/obj/" + objectKey).utf8))
    }

    /// First 16 bytes of HMAC-SHA256(HKDF(master, info "recap/v1/keycheck"), "recap-key-check").
    var keyCheck: Data {
        let checkKey = subkey(info: Data("recap/v1/keycheck".utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: Data("recap-key-check".utf8), using: checkKey)).prefix(16)
    }
}

enum ArchiveIdentity {
    /// Same canonical form the KeychainStore stores: 32 lowercase hex characters.
    static func isValidProfileID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Non-empty, at most 1024 UTF-8 bytes (the S3 limit), no control characters.
    static func validateObjectKey(_ objectKey: String) throws {
        let bytes = objectKey.utf8.count
        guard bytes > 0, bytes <= 1024,
              !objectKey.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ArchiveCryptoError.invalidObjectKey
        }
    }

    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw ArchiveCryptoError.randomUnavailable }
        return bytes
    }

    static func newMasterKeyData() throws -> Data { try randomBytes(ArchiveMasterKey.byteCount) }

    /// 128 random bits as 32 lowercase hex characters.
    static func newProfileID() throws -> String {
        try randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }
}

/// `RCA1` header, 16 bytes:
///   0..<4   magic "RCA1"
///   4       key id (u8)
///   5       chunk size log2 (u8), always 20 (1 MiB)
///   6..<8   reserved, zero
///   8..<16  plaintext size (u64, big-endian)
/// Then `chunkCount` chunks, each: 12-byte random nonce, ciphertext (1 MiB, the last one 0...1 MiB), 16-byte tag.
/// There is always at least one chunk, so an empty plaintext is one empty final chunk.
struct RCA1Header: Equatable {
    static let size = 16
    static let magic = Data("RCA1".utf8)
    static let chunkSizeLog2: UInt8 = 20
    static let chunkSize = 1 << 20
    static let nonceSize = 12
    static let tagSize = 16
    /// Chunk indexes are u32, so at most 2^32 chunks.
    static let maxPlaintextSize = UInt64(1) << 52

    let keyID: UInt8
    let plaintextSize: UInt64

    init(keyID: UInt8, plaintextSize: UInt64) throws {
        guard plaintextSize <= Self.maxPlaintextSize else { throw ArchiveCryptoError.malformedHeader }
        self.keyID = keyID
        self.plaintextSize = plaintextSize
    }

    init(parsing data: Data) throws {
        let bytes = [UInt8](data.prefix(Self.size))
        guard bytes.count == Self.size else { throw ArchiveCryptoError.truncated }
        guard Data(bytes[0..<4]) == Self.magic, bytes[5] == Self.chunkSizeLog2, bytes[6] == 0, bytes[7] == 0 else {
            throw ArchiveCryptoError.malformedHeader
        }
        let size = bytes[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        try self.init(keyID: bytes[4], plaintextSize: size)
    }

    var bytes: Data {
        var out = Self.magic
        out.append(contentsOf: [keyID, Self.chunkSizeLog2, 0, 0])
        out.append(contentsOf: (0..<8).reversed().map { UInt8(truncatingIfNeeded: plaintextSize >> (UInt64($0) * 8)) })
        return out
    }

    var chunkCount: UInt64 {
        plaintextSize == 0 ? 1 : (plaintextSize + UInt64(Self.chunkSize) - 1) / UInt64(Self.chunkSize)
    }

    func plaintextLength(ofChunk index: UInt64) -> Int {
        index < chunkCount - 1 ? Self.chunkSize : Int(plaintextSize - (chunkCount - 1) * UInt64(Self.chunkSize))
    }

    /// Exact size of the whole sealed object.
    var sealedSize: UInt64 {
        UInt64(Self.size) + plaintextSize + chunkCount * UInt64(Self.nonceSize + Self.tagSize)
    }

    /// Additional data for chunk `index`: header (16) ‖ object key length (u32 BE) ‖ object key (UTF-8)
    /// ‖ chunk index (u32 BE) ‖ final flag (u8, 1 on the last chunk, else 0).
    func additionalData(objectKey: String, index: UInt64) -> Data {
        var aad = bytes
        let name = Data(objectKey.utf8)
        aad.append(contentsOf: Self.bigEndian32(UInt32(name.count)))
        aad.append(name)
        aad.append(contentsOf: Self.bigEndian32(UInt32(index)))
        aad.append(index == chunkCount - 1 ? 1 : 0)
        return aad
    }

    private static func bigEndian32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }
}

/// Streams plaintext into an `RCA1` object. The plaintext size is fixed up front because the header,
/// which carries it, is authenticated in every chunk. Each byte is copied once into a chunk buffer.
final class RCA1Sealer {
    private let header: RCA1Header
    private let objectKey: String
    private let cipherKey: SymmetricKey
    private let nonce: (UInt64) throws -> AES.GCM.Nonce
    private var chunk = Data()
    private var nextChunk: UInt64 = 0
    private var headerWritten = false
    private var closed = false

    convenience init(plaintextSize: UInt64, objectKey: String, masterKey: ArchiveMasterKey) throws {
        try self.init(plaintextSize: plaintextSize, objectKey: objectKey, masterKey: masterKey,
                      nonce: { _ in AES.GCM.Nonce() })
    }

    #if DEBUG
    /// Known-answer tests only: fixed nonces. Not compiled into a release build.
    convenience init(plaintextSize: UInt64, objectKey: String, masterKey: ArchiveMasterKey,
                     knownAnswerNonce: @escaping (UInt64) throws -> AES.GCM.Nonce) throws {
        try self.init(plaintextSize: plaintextSize, objectKey: objectKey, masterKey: masterKey, nonce: knownAnswerNonce)
    }
    #endif

    private init(plaintextSize: UInt64, objectKey: String, masterKey: ArchiveMasterKey,
                 nonce: @escaping (UInt64) throws -> AES.GCM.Nonce) throws {
        header = try RCA1Header(keyID: masterKey.keyID, plaintextSize: plaintextSize)
        cipherKey = try masterKey.objectCipherKey(for: objectKey)
        self.objectKey = objectKey
        self.nonce = nonce
    }

    /// Returns the header (on the first call) and every chunk these bytes complete.
    /// Throws `sizeMismatch` as soon as more bytes arrive than were declared.
    func update(_ bytes: Data) throws -> Data {
        try guarded { try drain(bytes, finishing: false) }
    }

    /// Seals what remains. Throws `sizeMismatch` unless exactly the declared number of bytes arrived.
    func finish() throws -> Data {
        try guarded {
            let out = try drain(Data(), finishing: true)
            guard nextChunk == header.chunkCount, chunk.isEmpty else { throw ArchiveCryptoError.sizeMismatch }
            closed = true
            return out
        }
    }

    private func guarded(_ body: () throws -> Data) throws -> Data {
        guard !closed else { throw ArchiveCryptoError.unusable }
        do { return try body() } catch { closed = true; throw error }
    }

    private func drain(_ input: Data, finishing: Bool) throws -> Data {
        var out = Data()
        if !headerWritten { out.append(header.bytes); headerWritten = true }
        var position = input.startIndex
        while nextChunk < header.chunkCount {
            let length = header.plaintextLength(ofChunk: nextChunk)
            let take = min(length - chunk.count, input.endIndex - position)
            chunk.append(input[position..<(position + take)])
            position += take
            // Only an empty plaintext has a zero-length chunk; it is sealed at finish.
            guard chunk.count == length, length > 0 || finishing else { break }
            let box = try AES.GCM.seal(chunk, using: cipherKey, nonce: try nonce(nextChunk),
                                       authenticating: header.additionalData(objectKey: objectKey, index: nextChunk))
            out.append(box.nonce.withUnsafeBytes { Data($0) })
            out.append(box.ciphertext)
            out.append(box.tag)
            chunk.removeAll(keepingCapacity: true)
            nextChunk += 1
        }
        guard position == input.endIndex else { throw ArchiveCryptoError.sizeMismatch }
        return out
    }
}

/// Streams an `RCA1` object back to plaintext, one verified chunk at a time.
/// Plaintext returned by `update` is authentic chunk by chunk, but the object is whole only once `finish()`
/// returns: a caller writes output to a temporary file and renames it only after `finish()`.
final class RCA1Opener {
    private let objectKey: String
    private let masterKey: ArchiveMasterKey
    private let cipherKey: SymmetricKey
    private(set) var header: RCA1Header?
    /// A partial header, then a partial sealed chunk.
    private var pending = Data()
    private var nextChunk: UInt64 = 0
    private var closed = false

    init(objectKey: String, masterKey: ArchiveMasterKey) throws {
        cipherKey = try masterKey.objectCipherKey(for: objectKey)
        self.objectKey = objectKey
        self.masterKey = masterKey
    }

    func update(_ bytes: Data) throws -> Data {
        guard !closed else { throw ArchiveCryptoError.unusable }
        do { return try drain(bytes) } catch { closed = true; throw error }
    }

    /// Throws unless every chunk arrived and authenticated.
    func finish() throws {
        guard !closed else { throw ArchiveCryptoError.unusable }
        closed = true
        guard let header, nextChunk == header.chunkCount, pending.isEmpty else { throw ArchiveCryptoError.truncated }
    }

    private func drain(_ input: Data) throws -> Data {
        var position = input.startIndex
        func fill(to count: Int) {
            let take = min(count - pending.count, input.endIndex - position)
            pending.append(input[position..<(position + take)])
            position += take
        }
        if header == nil {
            fill(to: RCA1Header.size)
            guard pending.count == RCA1Header.size else { return Data() }
            let parsed = try RCA1Header(parsing: pending)
            guard parsed.keyID == masterKey.keyID else { throw ArchiveCryptoError.wrongKeyID }
            header = parsed
            pending.removeAll(keepingCapacity: true)
        }
        guard let header else { return Data() }
        var out = Data()
        while nextChunk < header.chunkCount {
            let length = header.plaintextLength(ofChunk: nextChunk)
            fill(to: RCA1Header.nonceSize + length + RCA1Header.tagSize)
            guard pending.count == RCA1Header.nonceSize + length + RCA1Header.tagSize else { break }
            let plaintext: Data
            do {
                // `pending` always starts at index 0: it is only appended to and emptied.
                let box = try AES.GCM.SealedBox(
                    nonce: AES.GCM.Nonce(data: pending[0..<RCA1Header.nonceSize]),
                    ciphertext: pending[RCA1Header.nonceSize..<(RCA1Header.nonceSize + length)],
                    tag: pending[(RCA1Header.nonceSize + length)...])
                plaintext = try AES.GCM.open(box, using: cipherKey,
                                             authenticating: header.additionalData(objectKey: objectKey, index: nextChunk))
            } catch {
                throw ArchiveCryptoError.authenticationFailed
            }
            guard plaintext.count == length else { throw ArchiveCryptoError.authenticationFailed }
            out.append(plaintext)
            pending.removeAll(keepingCapacity: true)
            nextChunk += 1
        }
        guard position == input.endIndex else { throw ArchiveCryptoError.trailingData }
        return out
    }
}

enum ArchiveCrypto {
    /// Seals a whole plaintext held in memory.
    static func seal(_ plaintext: Data, objectKey: String, masterKey: ArchiveMasterKey) throws -> Data {
        let sealer = try RCA1Sealer(plaintextSize: UInt64(plaintext.count), objectKey: objectKey, masterKey: masterKey)
        var out = try sealer.update(plaintext)
        out.append(try sealer.finish())
        return out
    }

    /// Opens a whole object held in memory. Returns plaintext only when every chunk checks.
    static func open(_ sealed: Data, objectKey: String, masterKey: ArchiveMasterKey) throws -> Data {
        let header = try RCA1Header(parsing: sealed)
        guard header.keyID == masterKey.keyID else { throw ArchiveCryptoError.wrongKeyID }
        if UInt64(sealed.count) < header.sealedSize { throw ArchiveCryptoError.truncated }
        if UInt64(sealed.count) > header.sealedSize { throw ArchiveCryptoError.trailingData }
        let opener = try RCA1Opener(objectKey: objectKey, masterKey: masterKey)
        let plaintext = try opener.update(sealed)
        try opener.finish()
        return plaintext
    }
}

/// `meta/profile.rcp`: plaintext JSON naming the profile id and the key check, so a recovery code and a bucket
/// can be checked before any download. Keys sorted: {"key_check":"<32 hex>","key_id":1,"profile_id":"<32 hex>","version":1}.
struct ArchiveProfileRecord: Equatable {
    static let objectKey = "meta/profile.rcp"
    static let version = 1
    let profileID: String
    let keyID: UInt8
    let keyCheck: Data

    init(masterKey: ArchiveMasterKey) {
        profileID = masterKey.profileID
        keyID = masterKey.keyID
        keyCheck = masterKey.keyCheck
    }

    private struct Wire: Decodable {
        let version: Int
        let profile_id: String
        let key_id: Int
        let key_check: String
    }

    init(parsing data: Data) throws {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.version == Self.version,
              ArchiveIdentity.isValidProfileID(wire.profile_id), (1...255).contains(wire.key_id),
              wire.key_check.utf8.count == 32, let check = Self.hexBytes(wire.key_check) else {
            throw ArchiveCryptoError.invalidProfileRecord
        }
        profileID = wire.profile_id
        keyID = UInt8(wire.key_id)
        keyCheck = check
    }

    /// Every field is validated hex or a number on the way in, so nothing here needs JSON escaping.
    var encoded: Data {
        let check = keyCheck.map { String(format: "%02x", $0) }.joined()
        return Data(#"{"key_check":"\#(check)","key_id":\#(keyID),"profile_id":"\#(profileID)","version":\#(Self.version)}"#.utf8)
    }

    /// The key check compares in constant time.
    func isProven(by masterKey: ArchiveMasterKey) -> Bool {
        profileID == masterKey.profileID && keyID == masterKey.keyID
            && ArchiveIdentity.constantTimeEqual(keyCheck, masterKey.keyCheck)
    }

    private static func hexBytes(_ text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c { case 48...57: return c - 48; case 97...102: return c - 87; default: return nil }
        }
        var out = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
            out.append(high << 4 | low)
        }
        return out
    }
}
