import XCTest
@testable import Recap

/// Synthetic keys only. The expected codes were computed independently in Python (A3-REPORT.md).
final class RecoveryCodeTests: XCTestCase {
    static let fixtureCode = "04002-0G30G-2GC1R-81450-P30D1-R7H04-8J2CA-1A5GQ-30CHM-6RW3M-F1YJ8-HETR0"
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    func testKnownAnswerCodes() throws {
        let fixture = try RecoveryCode(masterKey: Data(0..<32))
        XCTAssertEqual(fixture.displayText, Self.fixtureCode)
        XCTAssertEqual(fixture.groups.count, 12)
        XCTAssertTrue(fixture.groups.allSatisfy { $0.count == 5 })
        XCTAssertEqual(try RecoveryCode(masterKey: Data(repeating: 0xff, count: 32)).displayText,
                       "07ZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ-ZZYAF-VFK9G")
        XCTAssertEqual(try RecoveryCode(masterKey: Data(count: 32)).displayText,
                       "04000-00000-00000-00000-00000-00000-00000-00000-00000-00000-0006K-XZQN0")
        XCTAssertTrue(try RecoveryCode(parsing: Self.fixtureCode).keyData == Data(0..<32))
    }

    func testRoundTripAndForgivingInput() throws {
        for _ in 0..<20 {
            let key = try ArchiveIdentity.newMasterKeyData()
            let code = try RecoveryCode(masterKey: key)
            XCTAssertTrue(try RecoveryCode(parsing: code.displayText).keyData == key)
            XCTAssertTrue(try RecoveryCode(parsing: code.displayText.lowercased()).keyData == key)
            XCTAssertTrue(try RecoveryCode(parsing: code.groups.joined(separator: " ")).keyData == key)
            XCTAssertTrue(try RecoveryCode(parsing: code.groups.joined(separator: "\n")).keyData == key)
            XCTAssertTrue(try RecoveryCode(parsing: code.groups.joined()).keyData == key)
        }
        // Crockford aliases: O reads as 0, I and L as 1.
        let aliased = Self.fixtureCode.replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "L")
        XCTAssertTrue(try RecoveryCode(parsing: aliased).keyData == Data(0..<32))
        XCTAssertTrue(try RecoveryCode(parsing: Self.fixtureCode.replacingOccurrences(of: "1", with: "I")).keyData == Data(0..<32))
    }

    /// Every one-symbol substitution at every position fails, deterministically for the fixture code.
    func testEveryOneCharacterTypoFailsTheChecksum() throws {
        let symbols = Array(Self.fixtureCode.filter { $0 != "-" })
        XCTAssertEqual(symbols.count, 60)
        var checked = 0
        for position in symbols.indices {
            for replacement in Self.alphabet where replacement != symbols[position] {
                var typo = symbols
                typo[position] = replacement
                XCTAssertThrowsError(try RecoveryCode(parsing: String(typo))) { error in
                    let reason = error as? RecoveryCodeError
                    // The last symbol carries one checksum bit and four zero bits.
                    XCTAssertTrue(reason == .checksumMismatch || (position == 59 && reason == .nonZeroPadding),
                                  "position \(position)")
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 60 * 31)
        // Swapping two neighbours that differ fails too.
        for position in 0..<(symbols.count - 1) where symbols[position] != symbols[position + 1] {
            var swapped = symbols
            swapped.swapAt(position, position + 1)
            XCTAssertThrowsError(try RecoveryCode(parsing: String(swapped)), "swap at \(position)")
        }
    }

    func testMalformedCodesAreRejectedWithoutContent() throws {
        let symbols = Self.fixtureCode.filter { $0 != "-" }
        XCTAssertThrowsError(try RecoveryCode(parsing: String(symbols.dropLast()))) {
            XCTAssertEqual($0 as? RecoveryCodeError, .wrongLength)
        }
        XCTAssertThrowsError(try RecoveryCode(parsing: symbols + "0")) { XCTAssertEqual($0 as? RecoveryCodeError, .wrongLength) }
        XCTAssertThrowsError(try RecoveryCode(parsing: "")) { XCTAssertEqual($0 as? RecoveryCodeError, .wrongLength) }
        for bad in ["U", "*", "é", "_"] {
            XCTAssertThrowsError(try RecoveryCode(parsing: String(symbols.dropLast()) + bad)) {
                XCTAssertEqual($0 as? RecoveryCodeError, .invalidCharacter)
            }
        }
        // A well-formed code for version 2 passes its checksum and is refused by version.
        let body = Data([2]) + Data(0..<32)
        let versionTwo = String(decoding: RecoveryCode.encode(body + RecoveryCode.checksum(body)), as: UTF8.self)
        XCTAssertThrowsError(try RecoveryCode(parsing: versionTwo)) {
            XCTAssertEqual($0 as? RecoveryCodeError, .unsupportedVersion)
        }
        for count in [0, 31, 33] {
            XCTAssertThrowsError(try RecoveryCode(masterKey: Data(count: count))) {
                XCTAssertEqual($0 as? RecoveryCodeError, .invalidKey)
            }
        }
        let code = try RecoveryCode(masterKey: Data(0..<32))
        XCTAssertEqual(String(describing: code), "Recovery code (redacted)")
        XCTAssertEqual(String(reflecting: code), "Recovery code (redacted)")
        XCTAssertTrue(Mirror(reflecting: code).children.isEmpty)
    }

    func testConfirmationNeedsExactlyTheLastTwoGroups() throws {
        let code = try RecoveryCode(masterKey: Data(0..<32))
        XCTAssertTrue(code.confirms(lastTwoGroups: "F1YJ8-HETR0"))
        XCTAssertTrue(code.confirms(lastTwoGroups: "f1yj8 hetro")) // lower case, space, O for 0
        XCTAssertTrue(code.confirms(lastTwoGroups: "F1YJ8HETR0"))
        for wrong in ["", "F1YJ8", "F1YJ8-HETR1", "6RW3M-F1YJ8", "HETR0-F1YJ8", "F1YJ8-HETR0-0", "F1YJ8-HETRU", Self.fixtureCode] {
            XCTAssertFalse(code.confirms(lastTwoGroups: wrong), wrong)
        }
    }

    func testKeyFromCodeMatchesTheKeyCheck() throws {
        let keyData = try ArchiveIdentity.newMasterKeyData()
        let profile = try ArchiveIdentity.newProfileID()
        let original = try ArchiveMasterKey(keyData: keyData, profileID: profile)
        let recovered = try RecoveryCode(parsing: RecoveryCode(masterKey: keyData).displayText).masterKey(profileID: profile)
        XCTAssertTrue(ArchiveProfileRecord(masterKey: original).isProven(by: recovered))
        let sealed = try ArchiveCrypto.seal(Data("journal line".utf8), objectKey: "journal/2026/11/11/x-1-1.rcj", masterKey: original)
        XCTAssertEqual(try ArchiveCrypto.open(sealed, objectKey: "journal/2026/11/11/x-1-1.rcj", masterKey: recovered),
                       Data("journal line".utf8))
        let otherCode = try RecoveryCode(masterKey: ArchiveIdentity.newMasterKeyData())
        XCTAssertFalse(ArchiveProfileRecord(masterKey: original).isProven(by: try otherCode.masterKey(profileID: profile)))
    }
}
