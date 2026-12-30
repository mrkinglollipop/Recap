import CryptoKit
import XCTest
@testable import Recap

/// Every key here is synthetic: generated in the test, or the fixed 00...1f fixture for known answers.
final class ArchiveCryptoTests: XCTestCase {
    static let chunk = RCA1Header.chunkSize
    static let objectName = "audio/2026/11/11/20261111T120000Z-0f8e5c1a-2b3d-4e6f-8a9b-0c1d2e3f4a5b.rca"
    static let fixtureProfile = "00112233445566778899aabbccddeeff"

    private func randomKey(profile: String? = nil) throws -> ArchiveMasterKey {
        try ArchiveMasterKey(keyData: ArchiveIdentity.newMasterKeyData(), profileID: profile ?? ArchiveIdentity.newProfileID())
    }
    private func fixtureKey() throws -> ArchiveMasterKey {
        try ArchiveMasterKey(keyData: Data(0..<32), profileID: Self.fixtureProfile)
    }
    private func pattern(_ count: Int, seed: UInt8 = 0) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private func bytes(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }
    private func assertOpenFails(_ sealed: Data, objectKey: String = objectName, key: ArchiveMasterKey,
                                 _ expected: ArchiveCryptoError? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ArchiveCrypto.open(sealed, objectKey: objectKey, masterKey: key), file: file, line: line) {
            if let expected { XCTAssertEqual($0 as? ArchiveCryptoError, expected, file: file, line: line) }
        }
        // The streaming opener refuses too: it either throws or never finishes.
        do {
            let opener = try RCA1Opener(objectKey: objectKey, masterKey: key)
            _ = try opener.update(sealed)
            try opener.finish()
            XCTFail("streaming open accepted a bad object", file: file, line: line)
        } catch {}
    }
    /// Byte offset of chunk `index` in a sealed object.
    private func chunkOffset(_ index: Int) -> Int { RCA1Header.size + index * (Self.chunk + 28) }

    // MARK: Round trip

    func testRoundTripAtEveryChunkBoundary() throws {
        let key = try randomKey()
        for size in [0, 1, 4096, Self.chunk - 1, Self.chunk, Self.chunk + 1, 2 * Self.chunk, 2 * Self.chunk + 12_345] {
            let plaintext = try ArchiveIdentity.randomBytes(size)
            let sealed = try ArchiveCrypto.seal(plaintext, objectKey: Self.objectName, masterKey: key)
            let chunks = size == 0 ? 1 : (size + Self.chunk - 1) / Self.chunk
            XCTAssertEqual(sealed.count, 16 + size + 28 * chunks, "size \(size)")
            XCTAssertEqual(try RCA1Header(parsing: sealed), try RCA1Header(keyID: 1, plaintextSize: UInt64(size)))
            XCTAssertTrue(try ArchiveCrypto.open(sealed, objectKey: Self.objectName, masterKey: key) == plaintext, "size \(size)")
        }
    }

    func testStreamingInOddPiecesMatchesWholeObject() throws {
        let key = try randomKey()
        let plaintext = pattern(2 * Self.chunk + 777)
        let sealer = try RCA1Sealer(plaintextSize: UInt64(plaintext.count), objectKey: Self.objectName, masterKey: key)
        var sealed = Data()
        var offset = 0
        while offset < plaintext.count {
            let piece = min(65_537, plaintext.count - offset)
            sealed.append(try sealer.update(plaintext.subdata(in: offset..<(offset + piece))))
            offset += piece
        }
        sealed.append(try sealer.finish())
        XCTAssertThrowsError(try sealer.update(Data([1]))) { XCTAssertEqual($0 as? ArchiveCryptoError, .unusable) }
        XCTAssertTrue(try ArchiveCrypto.open(sealed, objectKey: Self.objectName, masterKey: key) == plaintext)

        let opener = try RCA1Opener(objectKey: Self.objectName, masterKey: key)
        var opened = Data()
        offset = 0
        while offset < sealed.count {
            // 7-byte pieces split the header; then pieces that straddle chunk boundaries.
            let piece = min(offset < 64 ? 7 : 300_001, sealed.count - offset)
            // Slices with a non-zero start index exercise the index arithmetic.
            opened.append(try opener.update(sealed[offset..<(offset + piece)]))
            offset += piece
        }
        try opener.finish()
        XCTAssertTrue(opened == plaintext)
    }

    func testSealerRejectsTooFewOrTooManyBytes() throws {
        let key = try randomKey()
        let short = try RCA1Sealer(plaintextSize: 10, objectKey: Self.objectName, masterKey: key)
        _ = try short.update(pattern(9))
        XCTAssertThrowsError(try short.finish()) { XCTAssertEqual($0 as? ArchiveCryptoError, .sizeMismatch) }
        let long = try RCA1Sealer(plaintextSize: 10, objectKey: Self.objectName, masterKey: key)
        XCTAssertThrowsError(try long.update(pattern(11))) { XCTAssertEqual($0 as? ArchiveCryptoError, .sizeMismatch) }
        XCTAssertThrowsError(try long.finish()) { XCTAssertEqual($0 as? ArchiveCryptoError, .unusable) }
        let empty = try RCA1Sealer(plaintextSize: 0, objectKey: Self.objectName, masterKey: key)
        XCTAssertThrowsError(try empty.update(Data([0]))) { XCTAssertEqual($0 as? ArchiveCryptoError, .sizeMismatch) }
        XCTAssertThrowsError(try RCA1Header(keyID: 1, plaintextSize: RCA1Header.maxPlaintextSize + 1))
        XCTAssertThrowsError(try ArchiveCrypto.seal(Data(), objectKey: "", masterKey: key)) {
            XCTAssertEqual($0 as? ArchiveCryptoError, .invalidObjectKey)
        }
        XCTAssertThrowsError(try ArchiveCrypto.seal(Data(), objectKey: "audio/a\nb", masterKey: key))
    }

    // MARK: Tamper, truncation, reorder, swapped object key, wrong key

    func testTamperingAnyByteRegionFails() throws {
        let key = try randomKey()
        let plaintext = pattern(Self.chunk + 100)
        let sealed = try ArchiveCrypto.seal(plaintext, objectKey: Self.objectName, masterKey: key)
        let finalChunk = chunkOffset(1)
        // header: magic, key id, chunk log2, reserved, size; chunk 0 nonce, ciphertext, tag; final chunk nonce, ciphertext, tag.
        let offsets = [0, 3, 4, 5, 6, 7, 8, 15,
                       16, 16 + 11, 16 + 12, 16 + 12 + Self.chunk / 2, finalChunk - 16, finalChunk - 1,
                       finalChunk, finalChunk + 12, finalChunk + 12 + 99, sealed.count - 1]
        for offset in offsets {
            var tampered = sealed
            tampered[offset] ^= 0x01
            assertOpenFails(tampered, key: key)
        }
        // A changed size field that keeps the layout consistent still fails: the header is in every chunk's AAD.
        var resized = sealed
        resized[15] ^= 0x01 // plaintext size 1 MiB + 100 → 1 MiB + 101; then add one byte so the length matches.
        resized.append(0)
        assertOpenFails(resized, key: key, .authenticationFailed)
    }

    func testTruncationAndTrailingBytesFail() throws {
        let key = try randomKey()
        let sealed = try ArchiveCrypto.seal(pattern(2 * Self.chunk + 50), objectKey: Self.objectName, masterKey: key)
        for length in [0, 15, 16, 16 + 27, chunkOffset(1), chunkOffset(2), chunkOffset(2) + 40, sealed.count - 1] {
            assertOpenFails(sealed.prefix(length), key: key)
        }
        assertOpenFails(sealed + Data([0]), key: key, .trailingData)
        // Drop the final chunk and rewrite the header to claim exactly two full chunks: the header is
        // authenticated, and chunk 1 was sealed as not final, so it fails.
        var cut = Data(sealed.prefix(chunkOffset(2)))
        let claimed = UInt64(2 * Self.chunk)
        for index in 0..<8 { cut[8 + index] = UInt8(truncatingIfNeeded: claimed >> (8 * UInt64(7 - index))) }
        assertOpenFails(cut, key: key, .authenticationFailed)
        // The same cut with the original header would need a third chunk.
        assertOpenFails(sealed.prefix(chunkOffset(2)), key: key, .truncated)
    }

    func testReorderedOrDuplicatedChunksFail() throws {
        let key = try randomKey()
        let sealed = try ArchiveCrypto.seal(pattern(3 * Self.chunk), objectKey: Self.objectName, masterKey: key)
        let size = Self.chunk + 28
        func chunk(_ i: Int) -> Data { sealed.subdata(in: chunkOffset(i)..<(chunkOffset(i) + size)) }
        let header = sealed.prefix(16)
        assertOpenFails(header + chunk(1) + chunk(0) + chunk(2), key: key, .authenticationFailed)
        assertOpenFails(header + chunk(0) + chunk(2) + chunk(1), key: key, .authenticationFailed)
        assertOpenFails(header + chunk(0) + chunk(0) + chunk(2), key: key, .authenticationFailed)
        // The final chunk moved earlier fails on its final flag as well as its index.
        assertOpenFails(header + chunk(2) + chunk(1) + chunk(0), key: key, .authenticationFailed)
    }

    func testSwappedObjectKeyFails() throws {
        let key = try randomKey()
        let other = "audio/2026/11/11/20261111T130000Z-11111111-2222-3333-4444-555555555555.rca"
        let plaintext = pattern(2 * Self.chunk)
        let sealedA = try ArchiveCrypto.seal(plaintext, objectKey: Self.objectName, masterKey: key)
        let sealedB = try ArchiveCrypto.seal(plaintext, objectKey: other, masterKey: key)
        // A renamed object (or a file uploaded under the wrong key) does not open.
        assertOpenFails(sealedA, objectKey: other, key: key, .authenticationFailed)
        assertOpenFails(sealedB, objectKey: Self.objectName, key: key, .authenticationFailed)
        // Splicing B's second chunk into A fails.
        let spliced = sealedA.prefix(chunkOffset(1)) + sealedB.suffix(from: chunkOffset(1))
        assertOpenFails(spliced, key: key, .authenticationFailed)
        // The AAD binding alone: same cipher key, only the AAD's object key differs. Proved through the header API.
        let header = try RCA1Header(keyID: 1, plaintextSize: 5)
        XCTAssertNotEqual(header.additionalData(objectKey: "a/bc", index: 0), header.additionalData(objectKey: "a/b", index: 0))
        XCTAssertNotEqual(hex(Data(try key.objectCipherKey(for: Self.objectName).withUnsafeBytes { Data($0) })),
                          hex(Data(try key.objectCipherKey(for: other).withUnsafeBytes { Data($0) })))
    }

    func testWrongKeyWrongProfileAndWrongKeyIDFail() throws {
        let profile = try ArchiveIdentity.newProfileID()
        let keyData = try ArchiveIdentity.newMasterKeyData()
        let key = try ArchiveMasterKey(keyData: keyData, profileID: profile)
        let sealed = try ArchiveCrypto.seal(pattern(5000), objectKey: Self.objectName, masterKey: key)
        assertOpenFails(sealed, key: try randomKey(profile: profile), .authenticationFailed)
        // Same key bytes under another profile id: the HKDF salt differs.
        assertOpenFails(sealed, key: try ArchiveMasterKey(keyData: keyData, profileID: ArchiveIdentity.newProfileID()),
                        .authenticationFailed)
        assertOpenFails(sealed, key: try ArchiveMasterKey(keyData: keyData, profileID: profile, keyID: 2), .wrongKeyID)
        XCTAssertNotEqual(key.keyCheck, try randomKey(profile: profile).keyCheck)
    }

    // MARK: Known answers (computed independently with OpenSSL libcrypto; see A3-REPORT.md)

    func testKnownAnswerVectors() throws {
        let key = try fixtureKey()
        XCTAssertEqual(hex(Data(try key.objectCipherKey(for: Self.objectName).withUnsafeBytes { Data($0) })),
                       "3373f3a0f65ea5f360b25bd5eed9332fd4e4ccd86c93b9683b31ed20195fe5f9")
        XCTAssertEqual(hex(key.keyCheck), "2a7aa14c4a1f168ebe326b0f483443db")

        func seal(_ plaintext: Data, nonce: @escaping (UInt64) -> [UInt8]) throws -> Data {
            let sealer = try RCA1Sealer(plaintextSize: UInt64(plaintext.count), objectKey: Self.objectName, masterKey: key,
                                        knownAnswerNonce: { try AES.GCM.Nonce(data: nonce($0)) })
            return try sealer.update(plaintext) + sealer.finish()
        }
        let small = Data("Recap RCA1 known answer.".utf8)
        let smallVector = "52434131011400000000000000000018a0a1a2a3a4a5a6a7a8a9aaab906b0a24f056b6e8cedf40b7c6d845da31b9f172bf1d4f53d6855ad3aee0fdd201e92017be8d86bc"
        XCTAssertEqual(hex(try seal(small) { _ in (0..<12).map { 0xa0 + $0 } }), smallVector)
        XCTAssertTrue(try ArchiveCrypto.open(bytes(smallVector), objectKey: Self.objectName, masterKey: key) == small)

        let emptyVector = "52434131011400000000000000000000b0b1b2b3b4b5b6b7b8b9babb5378248c071758ea12dfd407e8fdac3e"
        XCTAssertEqual(hex(try seal(Data()) { _ in (0..<12).map { 0xb0 + $0 } }), emptyVector)
        XCTAssertTrue(try ArchiveCrypto.open(bytes(emptyVector), objectKey: Self.objectName, masterKey: key).isEmpty)

        // Three chunks (two full, one of 4242 bytes): pins the index and final-flag layout of the AAD.
        let multi = Data((0..<(2 * Self.chunk + 4242)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        let sealed = try seal(multi) { index in (0..<12).map { UInt8(truncatingIfNeeded: 0xc0 + Int(index) * 16 + $0) } }
        XCTAssertEqual(sealed.count, 2_101_494)
        XCTAssertEqual(hex(Data(SHA256.hash(data: sealed))), "25c072ce3db4838e04fb31073a5a3e2657f852e3f4956fcc564cecf1085fb7f7")
        XCTAssertTrue(try ArchiveCrypto.open(sealed, objectKey: Self.objectName, masterKey: key) == multi)
    }

    // MARK: Key check and meta/profile.rcp

    func testProfileRecordProvesOnlyItsOwnKey() throws {
        let key = try fixtureKey()
        let record = ArchiveProfileRecord(masterKey: key)
        XCTAssertEqual(String(decoding: record.encoded, as: UTF8.self),
                       #"{"key_check":"2a7aa14c4a1f168ebe326b0f483443db","key_id":1,"profile_id":"00112233445566778899aabbccddeeff","version":1}"#)
        let parsed = try ArchiveProfileRecord(parsing: record.encoded)
        XCTAssertEqual(parsed, record)
        XCTAssertTrue(parsed.isProven(by: key))
        XCTAssertFalse(parsed.isProven(by: try randomKey(profile: Self.fixtureProfile)))
        XCTAssertFalse(parsed.isProven(by: try ArchiveMasterKey(keyData: Data(0..<32), profileID: ArchiveIdentity.newProfileID())))
        for bad in [#"{}"#, "not json",
                    #"{"key_check":"2a7aa14c4a1f168ebe326b0f483443db","key_id":1,"profile_id":"00112233445566778899aabbccddeeff","version":2}"#,
                    #"{"key_check":"2a7aa14c4a1f168ebe326b0f483443","key_id":1,"profile_id":"00112233445566778899aabbccddeeff","version":1}"#,
                    #"{"key_check":"2A7AA14C4A1F168EBE326B0F483443DB","key_id":1,"profile_id":"00112233445566778899aabbccddeeff","version":1}"#,
                    #"{"key_check":"2a7aa14c4a1f168ebe326b0f483443db","key_id":0,"profile_id":"00112233445566778899aabbccddeeff","version":1}"#,
                    #"{"key_check":"2a7aa14c4a1f168ebe326b0f483443db","key_id":1,"profile_id":"not-a-profile","version":1}"#] {
            XCTAssertThrowsError(try ArchiveProfileRecord(parsing: Data(bad.utf8))) {
                XCTAssertEqual($0 as? ArchiveCryptoError, .invalidProfileRecord)
            }
        }
    }

    func testMasterKeyRejectsBadInputAndNeverDescribesItself() throws {
        for count in [0, 16, 31, 33] {
            XCTAssertThrowsError(try ArchiveMasterKey(keyData: Data(count: count), profileID: Self.fixtureProfile)) {
                XCTAssertEqual($0 as? ArchiveCryptoError, .invalidMasterKey)
            }
        }
        for id in ["", "00112233445566778899AABBCCDDEEFF", "0011223344556677", "g0112233445566778899aabbccddeeff"] {
            XCTAssertThrowsError(try ArchiveMasterKey(keyData: Data(0..<32), profileID: id)) {
                XCTAssertEqual($0 as? ArchiveCryptoError, .invalidProfileID)
            }
        }
        let key = try fixtureKey()
        XCTAssertEqual(String(describing: key), "Archive master key (redacted)")
        XCTAssertEqual(String(reflecting: key), "Archive master key (redacted)")
        XCTAssertTrue(Mirror(reflecting: key).children.isEmpty)
        let generated = try (0..<4).map { _ in try ArchiveIdentity.newProfileID() }
        XCTAssertEqual(Set(generated).count, 4)
        XCTAssertTrue(generated.allSatisfy(ArchiveIdentity.isValidProfileID))
        XCTAssertNotEqual(try ArchiveIdentity.newMasterKeyData(), try ArchiveIdentity.newMasterKeyData())
    }

    /// The default sealer draws a fresh nonce for every chunk, not once per seal: one object's chunks share a
    /// per-object key, so a repeated nonce inside one object is the catastrophic GCM failure (C2).
    func testFreshNoncesDifferInEveryChunkAndEverySeal() throws {
        let key = try randomKey()
        // Three chunks of identical bytes, so only the nonce can tell them apart.
        let plaintext = Data(repeating: 0x5a, count: 2 * Self.chunk + 100)
        let a = try ArchiveCrypto.seal(plaintext, objectKey: Self.objectName, masterKey: key)
        let b = try ArchiveCrypto.seal(plaintext, objectKey: Self.objectName, masterKey: key)
        let sealer = try RCA1Sealer(plaintextSize: UInt64(plaintext.count), objectKey: Self.objectName, masterKey: key)
        var c = try sealer.update(plaintext.prefix(Self.chunk + 7))
        c.append(try sealer.update(plaintext.dropFirst(Self.chunk + 7)))
        c.append(try sealer.finish())
        func nonce(_ sealed: Data, _ index: Int) -> Data {
            sealed.subdata(in: chunkOffset(index)..<(chunkOffset(index) + 12))
        }
        for sealed in [a, b, c] {
            XCTAssertEqual(try RCA1Header(parsing: sealed).chunkCount, 3)
            XCTAssertEqual(sealed.count, chunkOffset(3) - Self.chunk + 100)
            XCTAssertEqual(Set((0..<3).map { nonce(sealed, $0) }).count, 3, "a nonce repeats inside one object")
        }
        for index in 0..<3 {
            XCTAssertNotEqual(nonce(a, index), nonce(b, index), "chunk \(index) reused a nonce across seals")
        }
        XCTAssertEqual(Set([a, b, c].flatMap { sealed in (0..<3).map { nonce(sealed, $0) } }).count, 9)
        XCTAssertEqual(try ArchiveCrypto.open(c, objectKey: Self.objectName, masterKey: key), plaintext)
        XCTAssertNotEqual(a, b)
    }
}
