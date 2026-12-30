import XCTest
import GRDB
@testable import Recap

final class AccountRecoveryTests: XCTestCase {

    // MARK: The 28-character code

    func testCodeFormatIsFixedByteForByte() throws {
        XCTAssertEqual(try AccountRecoveryCode(bytes: Data(count: 16)).text, "0000-0000-0000-0000-0000-0000-0000")
        XCTAssertEqual(try AccountRecoveryCode(bytes: Data(repeating: 255, count: 16)).text, "ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZWYX")
        let fixed = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        XCTAssertEqual(try AccountRecoveryCode(bytes: fixed).text, "008J-4CT4-ANK7-F24S-NAXW-SQFE-ZWKP")
        XCTAssertThrowsError(try AccountRecoveryCode(bytes: Data(count: 15)))
        for _ in 0..<500 {
            let code = try AccountRecoveryCode.generate()
            XCTAssertEqual(code.groups.count, 7)
            XCTAssertTrue(code.groups.allSatisfy { $0.count == 4 })
            XCTAssertFalse(code.characters.contains { "ILOU".contains($0) })
            XCTAssertEqual(AccountRecoveryCode.parse(code.text), .ok(code))
        }
        XCTAssertEqual(String(describing: try AccountRecoveryCode.generate()), "Recovery code (redacted)")
    }

    func testInputIgnoresCaseSpacesDashesInvisiblesAndReadsAliases() throws {
        let code = try AccountRecoveryCode.generate()
        for variant in [code.text.lowercased(), code.text.replacingOccurrences(of: "-", with: " "), code.characters,
                        "  " + code.text.replacingOccurrences(of: "-", with: "  ") + "\n",
                        code.text.replacingOccurrences(of: "-", with: "\u{2013}"),
                        code.text.replacingOccurrences(of: "-", with: "\u{200B}-\u{FEFF}")] {
            XCTAssertEqual(AccountRecoveryCode.parse(variant), .ok(code), variant)
        }
        let zeros = try AccountRecoveryCode(bytes: Data(count: 16)).text
        XCTAssertEqual(AccountRecoveryCode.parse(zeros.replacingOccurrences(of: "0", with: "O")), .ok(try AccountRecoveryCode(bytes: Data(count: 16))))
        XCTAssertEqual(AccountRecoveryCode.parse(zeros.replacingOccurrences(of: "0", with: "o")), .ok(try AccountRecoveryCode(bytes: Data(count: 16))))
        XCTAssertEqual(AccountRecoveryCode.parse(""), .length)
        XCTAssertEqual(AccountRecoveryCode.parse(String(code.characters.dropLast())), .length)
        let clean = Array(code.characters)
        XCTAssertEqual(AccountRecoveryCode.parse(String(clean[0..<9]) + "U" + String(clean[10...])), .character(group: 3))
        XCTAssertEqual(AccountRecoveryCode.parse(String(clean[0..<27]) + "!"), .character(group: 7))
    }

    /// "A typo is caught by group": every single wrong character, at every position, names its group.
    func testEverySingleWrongCharacterIsCaughtAndNamesItsGroup() throws {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var tried = 0
        for _ in 0..<24 {
            let code = Array(try AccountRecoveryCode.generate().characters)
            for at in 0..<28 {
                for replacement in alphabet where replacement != code[at] {
                    var typo = code; typo[at] = replacement
                    XCTAssertEqual(AccountRecoveryCode.parse(String(typo)), .checksum(group: at / 4 + 1))
                    tried += 1
                }
            }
        }
        XCTAssertGreaterThan(tried, 20_000)
        // Two swapped neighbours are still caught, without a group.
        var caught = 0, swaps = 0
        for _ in 0..<200 {
            var code = Array(try AccountRecoveryCode.generate().characters)
            let at = Int.random(in: 0..<27)
            guard code[at] != code[at + 1] else { continue }
            code.swapAt(at, at + 1); swaps += 1
            if case .checksum = AccountRecoveryCode.parse(String(code)) { caught += 1 }
        }
        XCTAssertEqual(caught, swaps)
    }

    func testWrapOpensOnlyWithItsCodeAccountKeyAndCodeID() throws {
        let code = try AccountRecoveryCode.generate(), other = try AccountRecoveryCode.generate()
        let key = Data(repeating: 7, count: 32), keyID = String(repeating: "b", count: 32), codeID = String(repeating: "c", count: 32)
        let wrap = try AccountRecoveryWrap.seal(key: key, code: code, accountID: "acct", keyID: keyID, codeID: codeID)
        XCTAssertEqual(wrap.count, 60)
        XCTAssertEqual(try AccountRecoveryWrap.open(wrap, code: code, accountID: "acct", keyID: keyID, codeID: codeID), key)
        XCTAssertThrowsError(try AccountRecoveryWrap.open(wrap, code: other, accountID: "acct", keyID: keyID, codeID: codeID))
        XCTAssertThrowsError(try AccountRecoveryWrap.open(wrap, code: code, accountID: "acct2", keyID: keyID, codeID: codeID))
        XCTAssertThrowsError(try AccountRecoveryWrap.open(wrap, code: code, accountID: "acct", keyID: codeID, codeID: codeID))
        XCTAssertThrowsError(try AccountRecoveryWrap.open(wrap, code: code, accountID: "acct", keyID: keyID, codeID: keyID))
        var flipped = wrap; flipped[20] ^= 1
        XCTAssertThrowsError(try AccountRecoveryWrap.open(flipped, code: code, accountID: "acct", keyID: keyID, codeID: codeID))
        XCTAssertNotEqual(try AccountRecoveryWrap.seal(key: key, code: code, accountID: "acct", keyID: keyID, codeID: codeID), wrap,
                          "a fresh nonce every time")
    }

    // MARK: Setup: show, type back, wrap upload, round trip

    private func profileRow(_ db: RecapDatabase) throws -> Row {
        try db.queue.read { try XCTUnwrap(Row.fetchOne($0, sql: "SELECT * FROM profile WHERE id = 1")) }
    }

    func testCodeIsNeverUploadedUnconfirmedAndTheRoundTripRecordsIt() async throws {
        let world = try RecoveryWorld(withCode: false)
        let phone = try world.phone(holdingKey: true)
        let pending = try await phone.service.makeCode(.setUp, account: world.account)
        XCTAssertEqual(pending.expectedRevision, 0)
        do { _ = try await phone.service.store(pending, account: world.account); XCTFail("stored unconfirmed") }
        catch { XCTAssertEqual(error as? RecoveryFlowError, .notTypedBack) }
        let groups = pending.code.groups
        var typo = Array(pending.code.characters); typo[13] = typo[13] == "A" ? "B" : "A"
        XCTAssertEqual(phone.service.typeBack(String(typo), for: pending), .wrongGroup(4))
        XCTAssertEqual(phone.service.typeBack(groups.prefix(3).joined(separator: "-"), for: pending), .incomplete)
        XCTAssertEqual(phone.service.typeBack(pending.code.text + "0", for: pending), .wrongGroup(nil))
        do { _ = try await phone.service.store(pending, account: world.account); XCTFail("stored after a wrong type-back") }
        catch { XCTAssertEqual(error as? RecoveryFlowError, .notTypedBack) }
        XCTAssertTrue(world.server.puts.isEmpty, "nothing reached the server before the whole code was typed back")
        XCTAssertNil(try profileRow(phone.db)["code_confirmed_at"] as Int64?)

        XCTAssertEqual(phone.service.typeBack(" " + pending.code.text.lowercased() + "\n", for: pending), .match)
        let outcome = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(outcome, .stored(revision: 1))
        XCTAssertTrue(world.opens(pending.code))
        let row = try profileRow(phone.db)
        XCTAssertEqual(row["code_confirmed_at"] as Int64?, 1_731_400_000_000)
        XCTAssertEqual(row["recovery_verified_at"] as Int64?, 1_731_400_000_000)
        XCTAssertEqual(row["wrap_revision"] as Int?, 1)
        XCTAssertTrue(try phone.service.status().isSetUp)
        XCTAssertEqual(world.server.calls.filter { $0 == "recovery" }.count, 2, "fetched before, and again for the round trip")
    }

    func testFailedUploadKeepsTheCodeAndRetriesWithTheSameOperation() async throws {
        let world = try RecoveryWorld(withCode: false)
        let phone = try world.phone(holdingKey: true)
        let pending = try await phone.service.makeCode(.setUp, account: world.account)
        phone.service.typeBack(pending.code.text, for: pending)
        world.server.failBefore["putRecovery"] = .offline
        let first = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(first, .retryLater)
        world.server.loseAnswer.insert("putRecovery")
        let lost = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(lost, .retryLater)
        let retried = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(retried, .stored(revision: 1), "the same operation id returns the first result")
        XCTAssertEqual(world.server.revision, 1)
        XCTAssertEqual(Set(world.server.puts.map(\.opId)).count, 1)
    }

    func testSetupKilledAfterTheServerStoredItIsRecordedNotRemade() async throws {
        let world = try RecoveryWorld(withCode: false)
        let phone = try world.phone(holdingKey: true)
        let pending = try await phone.service.makeCode(.setUp, account: world.account)
        phone.service.typeBack(pending.code.text, for: pending)
        world.server.loseAnswer.insert("putRecovery")
        _ = try await phone.service.store(pending, account: world.account) // then the app is killed
        XCTAssertNil(try profileRow(phone.db)["code_confirmed_at"] as Int64?)
        let relaunched = AccountRecoveryService(server: world.server, keys: phone.keys, database: phone.db, now: { 9 })
        do { _ = try await relaunched.makeCode(.setUp, account: world.account); XCTFail("made a second code") }
        catch { XCTAssertEqual(error as? AccountRecoveryService.MakeCodeError, .alreadySetUp) }
        XCTAssertEqual(try profileRow(phone.db)["wrap_revision"] as Int?, 1)
        XCTAssertNotNil(try profileRow(phone.db)["code_confirmed_at"] as Int64?)
        XCTAssertTrue(world.opens(pending.code), "the typed-back code is the live one")
    }

    func testOfflineSetupShowsNoCode() async throws {
        let world = try RecoveryWorld(withCode: false)
        let phone = try world.phone(holdingKey: true)
        world.server.offline = true
        do { _ = try await phone.service.makeCode(.setUp, account: world.account); XCTFail() }
        catch { XCTAssertEqual(error as? AccountRecoveryService.MakeCodeError, .offline) }
        let noKey = try world.phone(holdingKey: false, profileRow: true)
        do { _ = try await noKey.service.makeCode(.setUp, account: world.account); XCTFail() }
        catch { XCTAssertEqual(error as? AccountRecoveryService.MakeCodeError, .keyNotUsable) }
    }

    // MARK: Make a new one

    /// "A crash at each step leaves the old code working": every step before the server's one transaction.
    func testMakeANewOneCrashAtEachStepLeavesTheOldCodeWorking() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        try await phone.db.queue.write { try $0.execute(sql: "UPDATE profile SET wrap_revision = 1, code_confirmed_at = 500") }
        world.server.freshProof = true
        enum Step: CaseIterable { case made, typedBack, sentButRefusedOffline, proofAsked }
        for step in Step.allCases {
            let pending = try await phone.service.makeCode(.replace, account: world.account)
            if step != .made {
                phone.service.typeBack(pending.code.text, for: pending)
                if step == .sentButRefusedOffline {
                    world.server.failBefore["putRecovery"] = .offline
                    let outcome = try await phone.service.store(pending, account: world.account)
                    XCTAssertEqual(outcome, .retryLater)
                }
                if step == .proofAsked {
                    world.server.freshProof = false
                    let outcome = try await phone.service.store(pending, account: world.account)
                    XCTAssertEqual(outcome, .proofNeeded)
                    world.server.freshProof = true
                }
            }
            // Killed here: the pending code is gone with the process.
            XCTAssertTrue(world.opens(world.oldCode), "\(step): the old code still opens the key")
            XCTAssertFalse(world.opens(pending.code), "\(step)")
            XCTAssertEqual(world.server.revision, 1, "\(step)")
            let test = try await phone.service.test(world.oldCode!.text, account: world.account)
            XCTAssertEqual(test, .works, "\(step)")
        }
        // Completing it replaces the code: the old one stops working.
        let pending = try await phone.service.makeCode(.replace, account: world.account)
        phone.service.typeBack(pending.code.text, for: pending)
        let stored = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(stored, .stored(revision: 2))
        XCTAssertFalse(world.opens(world.oldCode))
        XCTAssertTrue(world.opens(pending.code))
        let oldTest = try await phone.service.test(world.oldCode!.text, account: world.account)
        XCTAssertEqual(oldTest, .doesNotOpen)
    }

    func testReplacementNeedsFreshProofAndRetriesTheSameCodeAfterIt() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        try await phone.db.queue.write { try $0.execute(sql: "UPDATE profile SET wrap_revision = 1, code_confirmed_at = 500") }
        let pending = try await phone.service.makeCode(.replace, account: world.account)
        phone.service.typeBack(pending.code.text, for: pending)
        let first = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(first, .proofNeeded)
        try await world.server.proveWithApple(token: world.account.token, identityToken: "t", nonce: "n", user: "u")
        let second = try await phone.service.store(pending, account: world.account)
        XCTAssertEqual(second, .stored(revision: 2))
        XCTAssertTrue(world.opens(pending.code))
    }

    func testAnotherPhonesNewerCodeRefusesThisOneAndIsRecorded() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        try await phone.db.queue.write {
            try $0.execute(sql: "UPDATE profile SET wrap_revision = 1, code_confirmed_at = 500, recovery_verified_at = 600")
        }
        world.server.freshProof = true
        let mine = try await phone.service.makeCode(.replace, account: world.account)
        // The other phone replaces it first.
        let theirs = try AccountRecoveryCode.generate(), theirID = try AccountRecoveryWrap.newID()
        world.server.wraps[world.key1ID] = (theirID, try AccountRecoveryWrap.seal(key: world.key1, code: theirs,
            accountID: world.account.accountID, keyID: world.key1ID, codeID: theirID))
        world.server.revision = 2; world.server.changedAt = 777
        phone.service.typeBack(mine.code.text, for: mine)
        let outcome = try await phone.service.store(mine, account: world.account)
        XCTAssertEqual(outcome, .changedElsewhere)
        XCTAssertTrue(world.opens(theirs))
        XCTAssertFalse(world.opens(mine.code))
        let status = await phone.service.reconcile(account: world.account)
        XCTAssertEqual(status?.revision, 2)
        XCTAssertNil(status?.lastTestedAt, "the last test was of the replaced code")
        XCTAssertEqual(status?.setUpAt, 777)
    }

    // MARK: Test recovery code

    func testTestRecoveryCodeWritesOnlyOnAMatch() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        var typo = Array(world.oldCode!.characters); typo[17] = typo[17] == "Q" ? "R" : "Q"
        let typoOutcome = try await phone.service.test(String(typo), account: world.account)
        XCTAssertEqual(typoOutcome, .typo(group: 5))
        XCTAssertTrue(world.server.calls.isEmpty, "a typo is caught before any request")
        let wrong = try await phone.service.test(try AccountRecoveryCode.generate().text, account: world.account)
        XCTAssertEqual(wrong, .doesNotOpen)
        XCTAssertNil(try profileRow(phone.db)["recovery_verified_at"] as Int64?)
        world.server.offline = true
        let offline = try await phone.service.test(world.oldCode!.text, account: world.account)
        XCTAssertEqual(offline, .offline)
        world.server.offline = false
        let works = try await phone.service.test(world.oldCode!.text.lowercased(), account: world.account)
        XCTAssertEqual(works, .works)
        XCTAssertEqual(try profileRow(phone.db)["recovery_verified_at"] as Int64?, 1_731_400_000_000)
        XCTAssertEqual(try profileRow(phone.db)["code_confirmed_at"] as Int64?, 500)
    }

    // MARK: The locked page

    func testOfflineNeverShowsTheLockedPage() async throws {
        let world = try RecoveryWorld()
        let newPhone = try world.phone(holdingKey: false)
        world.server.offline = true
        let offline = await newPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(offline, .offline)
        world.server.offline = false
        world.server.failBefore["keys"] = .offline // a 5xx or 429 maps here too
        let busy = await newPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(busy, .offline)
        world.server.failBefore["keys"] = .refused(418, "teapot")
        let refused = await newPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(refused, .offline)
        newPhone.keys.readError = ArchiveKeychainError.unavailable(-25308) // locked Keychain
        let unreadable = await newPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(unreadable, .offline, "a failed read is not \"no key\"")
        newPhone.keys.readError = nil
        let locked = await newPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(locked, .locked(LockedArchive(keyID: world.key1ID, ordinal: 1, objectCount: 1_240)))
        let oldPhone = try world.phone(holdingKey: true)
        let unlocked = await oldPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(unlocked, .unlocked(keyID: world.key1ID))
        world.server.keyRows[0].anchored = false
        let fresh = await newPhone.service.lockStatus(account: world.account)
        XCTAssertEqual(fresh, .noKeyYet)
    }

    /// "A code entry writes no synced item until confirmed."
    func testCodeEntryWritesTheDeviceCopyOnlyUntilTheOwnAccountIsConfirmed() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: false)
        var typo = Array(world.oldCode!.characters); typo[0] = typo[0] == "Z" ? "Y" : "Z"
        let typoOutcome = try await phone.service.enterCode(String(typo), account: world.account)
        XCTAssertEqual(typoOutcome, .typo(group: 1))
        XCTAssertTrue(world.server.calls.isEmpty)
        let wrong = try await phone.service.enterCode(try AccountRecoveryCode.generate().text, account: world.account)
        XCTAssertEqual(wrong, .doesNotOpen)
        XCTAssertTrue(phone.keys.device.isEmpty && phone.keys.synced.isEmpty && phone.keys.profileID == nil)
        let accepted = try await phone.service.enterCode(world.oldCode!.text, account: world.account)
        XCTAssertEqual(accepted, .accepted(AcceptedRecoveryKey(keyID: world.key1ID, ordinal: 1, isCurrent: true, linked: false,
                                                               objectCount: 1_240)))
        XCTAssertEqual(phone.keys.device.values.first, world.key1)
        XCTAssertTrue(phone.keys.synced.isEmpty, "no synced item before the own-Apple-Account answer")
        XCTAssertEqual(phone.keys.profileID, world.profileID)
        let afterEntry = await phone.service.lockStatus(account: world.account)
        XCTAssertEqual(afterEntry, .unlocked(keyID: world.key1ID))
        // "Keep the key on this iPhone only" writes nothing more; the own-account answer adds the synced copy.
        try phone.service.confirmOwnAccount(keyID: world.key1ID, ordinal: 1, account: world.account)
        XCTAssertEqual(phone.keys.synced.values.first, world.key1)
    }

    func testAKeyFailingItsCheckIsNeverWritten() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: false)
        let other = try ArchiveMasterKey(keyData: Data(repeating: 9, count: 32), profileID: world.profileID, keyID: 1)
        world.server.objects[ArchiveProfileRecord.objectKey] = ArchiveProfileRecord(masterKey: other).encoded
        let outcome = try await phone.service.enterCode(world.oldCode!.text, account: world.account)
        XCTAssertEqual(outcome, .doesNotOpen)
        world.server.objects[ArchiveProfileRecord.objectKey] = nil
        let unchecked = try await phone.service.enterCode(world.oldCode!.text, account: world.account)
        XCTAssertEqual(unchecked, .cannotCheck)
        XCTAssertTrue(phone.keys.device.isEmpty && phone.keys.synced.isEmpty && phone.keys.profileID == nil)
        // A phone holding another profile id refuses the key too.
        world.server.objects[ArchiveProfileRecord.objectKey] = try ArchiveProfileRecord(
            masterKey: ArchiveMasterKey(keyData: world.key1, profileID: world.profileID, keyID: 1)).encoded
        phone.keys.profileID = String(repeating: "f", count: 32)
        let different = try await phone.service.enterCode(world.oldCode!.text, account: world.account)
        XCTAssertEqual(different, .differentProfile)
        XCTAssertTrue(phone.keys.device.isEmpty)
    }

    // MARK: Start fresh

    /// "Start fresh keeps old rows and the old code reopens them."
    func testStartFreshKeepsOldRowsAndTheOldCodeReopensThem() async throws {
        let world = try RecoveryWorld()
        // A Quick Start phone: the profile row and its local rows came along, the key did not.
        let phone = try world.phone(holdingKey: false, profileRow: true)
        try await phone.db.queue.write { db in
            try db.execute(sql: "UPDATE profile SET account_key_id = NULL")
            try db.execute(sql: "INSERT INTO setting(key, value) VALUES ('fixture.kept', 'yes')")
        }
        let localTables = try await phone.db.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master")! }
        world.server.writer = false
        let held = await phone.service.lockStatus(account: world.account)
        guard case .locked = held else { return XCTFail("\(held)") }

        // Killed after the candidate was written: the server never heard of it, the old code still opens key 1.
        let (firstPrep, abandoned) = try await phone.service.prepareStartFresh(account: world.account)
        XCTAssertEqual(firstPrep, .ready)
        XCTAssertNotNil(abandoned)
        XCTAssertEqual(phone.keys.candidates.count, 1)
        XCTAssertEqual(world.server.keyRows.count, 1)
        XCTAssertTrue(world.opens(world.oldCode))

        let (prep, maybePending) = try await phone.service.prepareStartFresh(account: world.account)
        XCTAssertEqual(prep, .ready)
        let pending = try XCTUnwrap(maybePending)
        do { _ = try await phone.service.finishStartFresh(pending, account: world.account); XCTFail("sent before type-back") }
        catch { XCTAssertEqual(error as? RecoveryFlowError, .notTypedBack) }
        XCTAssertEqual(phone.service.typeBack(pending.code.text, for: pending), .match)
        let noProof = try await phone.service.finishStartFresh(pending, account: world.account)
        XCTAssertEqual(noProof, .store(.proofNeeded))
        XCTAssertEqual(world.server.keyRows.count, 1)
        world.server.freshProof = true
        let done = try await phone.service.finishStartFresh(pending, account: world.account)
        XCTAssertEqual(done, .done(ordinal: 2, keyCheckWritten: true))
        guard case .startFresh(let key2ID, let after, _) = pending.purpose else { return XCTFail() }
        XCTAssertEqual(after, world.key1ID)
        let key2 = try XCTUnwrap(phone.keys.candidates[key2ID])
        XCTAssertEqual(phone.keys.device["recap.account-key.\(world.account.accountID).\(key2ID).device"], key2)
        XCTAssertEqual(phone.keys.synced["recap.account-key.\(world.account.accountID).\(key2ID)"], key2)
        XCTAssertTrue(world.opens(pending.code, keyID: key2ID, key: key2))
        // meta/keycheck-2.rcp holds key 2's check; meta/profile.rcp (key 1's) is untouched.
        let check = try ArchiveProfileRecord(parsing: XCTUnwrap(world.server.objects["meta/keycheck-2.rcp"]))
        XCTAssertTrue(AccountKeyCheck.passes(key: key2, ordinal: 2, record: check))
        XCTAssertTrue(AccountKeyCheck.passes(key: world.key1, ordinal: 1,
            record: try ArchiveProfileRecord(parsing: XCTUnwrap(world.server.objects[ArchiveProfileRecord.objectKey]))))
        // Old rows stay: key 1's objects on the server, its wrap, and this phone's local rows.
        XCTAssertEqual(world.server.objectCounts[world.key1ID], 1_240)
        XCTAssertTrue(world.opens(world.oldCode))
        let row = try profileRow(phone.db)
        XCTAssertEqual(row["account_key_id"] as String?, key2ID)
        XCTAssertEqual(row["key_id"] as Int?, 2)
        XCTAssertNotNil(row["recovery_verified_at"] as Int64?)
        let tablesAfter = try await phone.db.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master")! }
        XCTAssertEqual(tablesAfter, localTables)
        let kept = try await phone.db.queue.read { db in try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'fixture.kept'") }
        XCTAssertEqual(kept, "yes")
        XCTAssertEqual(row["display_name"] as String?, "Mark")
        let older = await phone.service.lockedOlderKeys(account: world.account)
        XCTAssertEqual(older, [LockedArchive(keyID: world.key1ID, ordinal: 1, objectCount: 1_240)])

        // The old code, found later, reopens key 1 and links it under key 2.
        let reopened = try await phone.service.enterCode(world.oldCode!.text, account: world.account)
        XCTAssertEqual(reopened, .accepted(AcceptedRecoveryKey(keyID: world.key1ID, ordinal: 1, isCurrent: false, linked: true,
                                                               objectCount: 1_240)))
        XCTAssertNil(phone.keys.synced["recap.account-key.\(world.account.accountID).\(world.key1ID)"])
        let link = try XCTUnwrap(world.server.links[world.key1ID])
        XCTAssertEqual(link.newer, key2ID)
        XCTAssertEqual(try AccountKeyLink.open(link.link, olderID: world.key1ID, newer: key2, newerID: key2ID,
                                               accountID: world.account.accountID), world.key1)
        let olderAfter = await phone.service.lockedOlderKeys(account: world.account)
        XCTAssertEqual(olderAfter, [])
    }

    func testStartFreshKilledAfterTheServerStoredItAdoptsTheCandidate() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: false)
        world.server.freshProof = true
        let (_, maybePending) = try await phone.service.prepareStartFresh(account: world.account)
        let pending = try XCTUnwrap(maybePending)
        phone.service.typeBack(pending.code.text, for: pending)
        world.server.loseAnswer.insert("startFresh")
        let lost = try await phone.service.finishStartFresh(pending, account: world.account)
        XCTAssertEqual(lost, .store(.retryLater))
        XCTAssertTrue(phone.keys.device.isEmpty, "nothing adopted without the server's answer")
        // Killed. On relaunch the server lists the candidate's key as current.
        let relaunched = AccountRecoveryService(server: world.server, keys: phone.keys, database: phone.db, now: { 1 })
        let (resumed, none) = try await relaunched.prepareStartFresh(account: world.account)
        XCTAssertEqual(resumed, .resumed(ordinal: 2))
        XCTAssertNil(none)
        XCTAssertEqual(phone.keys.device.count, 1)
        XCTAssertEqual(phone.keys.synced.count, 1)
        XCTAssertTrue(world.opens(world.oldCode), "key 1's wrap and code are untouched")
        let status = await relaunched.lockStatus(account: world.account)
        guard case .unlocked = status else { return XCTFail("\(status)") }
    }

    func testStartFreshIsNotOfferedWhileThisPhoneHoldsTheKey() async throws {
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        let (prep, pending) = try await phone.service.prepareStartFresh(account: world.account)
        XCTAssertEqual(prep, .holdsKey)
        XCTAssertNil(pending)
        XCTAssertTrue(phone.keys.candidates.isEmpty)
        world.server.offline = true
        let fresh = try world.phone(holdingKey: false)
        let (offline, _) = try await fresh.service.prepareStartFresh(account: world.account)
        XCTAssertEqual(offline, .offline)
        XCTAssertTrue(fresh.keys.candidates.isEmpty)
    }

    // MARK: Wire shapes

    func testHTTPRequestsMatchTheServerRoutes() async throws {
        let http = FakeAccountHTTP()
        let server = RecapRecoveryServer(baseURL: URL(string: "https://example.invalid")!, http: http)
        http.responses = [(200, #"{"revision":3}"#), (403, #"{"error":"proof-needed"}"#), (409, #"{"error":"conflict"}"#),
                          (503, #"{"error":"busy"}"#), (412, ""), (200, "")]
        let body = RecoveryWrapBody(codeId: String(repeating: "c", count: 32), wrap: "AAAA", expectedRevision: 2,
                                    opId: "0f0e0d0c-0000-4000-8000-000000000000")
        let revision = try await server.putRecovery(token: "t", keyID: String(repeating: "b", count: 32), body: body)
        XCTAssertEqual(revision, 3)
        let put = http.requests[0]
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.url?.path, "/v1/me/recovery")
        XCTAssertEqual(put.value(forHTTPHeaderField: "X-Recap-Key-Id"), String(repeating: "b", count: 32))
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(put.httpBody)) as? [String: Any]
        XCTAssertEqual(Set((sent ?? [:]).keys), ["codeId", "wrap", "expectedRevision", "opId"])
        for expected in [RecoveryServerError.proofNeeded, .revisionChanged, .offline] {
            do { _ = try await server.putRecovery(token: "t", keyID: "k", body: body); XCTFail() }
            catch { XCTAssertEqual(error as? RecoveryServerError, expected) }
        }
        let meta = try await server.putMeta(token: "t", objectKey: "meta/keycheck-2.rcp", body: Data("x".utf8),
                                            keyID: String(repeating: "b", count: 32))
        XCTAssertEqual(meta, .exists)
        let metaPut = http.requests[4]
        XCTAssertEqual(metaPut.url?.path, "/v1/objects/meta/keycheck-2.rcp")
        XCTAssertEqual(metaPut.value(forHTTPHeaderField: "If-None-Match"), "*")
        XCTAssertEqual(metaPut.value(forHTTPHeaderField: "X-Recap-SHA256"),
                       "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881")
        let fresh = StartFreshBody(keyId: "k", after: nil, codeId: "c", wrap: "w", expectedRevision: 0, opId: "o")
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fresh)) as? [String: Any]
        XCTAssertTrue(encoded?["after"] is NSNull, "the server requires an explicit null")
        let offline = RecapRecoveryServer(baseURL: URL(string: "https://example.invalid")!, http: ThrowingHTTP())
        do { _ = try await offline.keys(token: "t"); XCTFail() } catch { XCTAssertEqual(error as? RecoveryServerError, .offline) }
    }
}

private struct ThrowingHTTP: AccountHTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) { throw URLError(.notConnectedToInternet) }
}
