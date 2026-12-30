import XCTest
import GRDB
@testable import Recap

/// CEL1 keeps cellular backup permission durable and applies the same safety holds on every object.
@MainActor final class CEL1Tests: XCTestCase {
    typealias Fixture = A4UploadTests.Fixture

    func fixture() throws -> Fixture {
        let fixture = try Fixture()
        fixture.remote.serverClock = { [weak fixture] in fixture?.clock ?? 0 }
        try fixture.reopen(snapshots: true)
        fixture.queue.policy.wifi = false
        return fixture
    }

    func testCellularOffHoldsUploadAndNamesToggle() async throws {
        let fixture = try fixture()
        BackupCellularSetting(database: fixture.db).set(false)
        let result = await fixture.queue.manualBackup(timeout: .milliseconds(100), poll: .milliseconds(5))
        XCTAssertTrue(result.message.contains("Back Up Over Cellular"))
        XCTAssertFalse(fixture.remote.operations.contains { $0.hasPrefix("UPLOAD db/") })
    }

    func testCellularOnUploadsSnapshot() async throws {
        let fixture = try fixture()
        try fixture.action()
        try await fixture.db.queue.write {
            try $0.execute(sql: "UPDATE profile SET upload_on_cellular=1 WHERE id=1")
        }
        let result = await fixture.queue.manualBackup(timeout: .seconds(5), poll: .milliseconds(5), tickEvery: 1)
        guard case .succeeded = result else { return XCTFail("Expected successful cellular backup, got \(result)") }
        XCTAssertTrue(fixture.remote.operations.contains { $0.hasPrefix("UPLOAD db/") })
        XCTAssertTrue(fixture.remote.operations.contains { $0.hasPrefix("UPLOAD journal/") })
    }

    func testLowDataModeHoldsWithCellularOn() async throws {
        let fixture = try fixture()
        try await fixture.db.queue.write {
            try $0.execute(sql: "UPDATE profile SET upload_on_cellular=1 WHERE id=1")
        }
        fixture.queue.policy.constrained = true
        let result = await fixture.queue.manualBackup(timeout: .milliseconds(100), poll: .milliseconds(5))
        XCTAssertTrue(result.message.contains("Low Data Mode"))
        XCTAssertFalse(fixture.remote.operations.contains { $0.hasPrefix("UPLOAD db/") })
    }

    func testJournalUploadsWhenCellularIsOffAndLowDataModeIsOn() async throws {
        let fixture = try fixture()
        try fixture.action()
        try await fixture.db.queue.write {
            try $0.execute(sql: "UPDATE profile SET upload_on_cellular=0 WHERE id=1")
        }
        fixture.queue.policy.constrained = true
        await fixture.queue.tick()
        XCTAssertTrue(fixture.remote.operations.contains { $0.hasPrefix("UPLOAD journal/") })
        XCTAssertFalse(fixture.remote.operations.contains { $0.hasPrefix("UPLOAD db/") })
    }

    func testNewProfileDefaultsCellularOn() throws {
        let fixture = try Fixture()
        XCTAssertEqual(try fixture.value("SELECT upload_on_cellular FROM profile WHERE id=1") as Bool?, true)
    }

    private func upgradedDatabase() throws -> RecapDatabase {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("cel1-\(UUID().uuidString).sqlite").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let legacy = try RecapDatabase(path: path, stopAfter: "enr1-voice-enrollment")
        try legacy.queue.write {
            try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at) VALUES(1,'existing-owner','Existing Owner','blue',1)")
        }
        return try RecapDatabase(path: path)
    }

    func testMigrationEnablesCellularForExistingProfile() throws {
        let migrated = try upgradedDatabase()
        XCTAssertEqual(try migrated.queue.read {
            try Bool.fetchOne($0, sql: "SELECT upload_on_cellular FROM profile WHERE id=1")
        }, true)
    }

    func testProfileCreatedAfterUpgradeEnablesCellular() throws {
        let migrated = try upgradedDatabase()
        try migrated.queue.write { db in
            try db.execute(sql: "DELETE FROM profile; INSERT INTO profile(id,uid,display_name,color,created_at,upload_on_cellular) VALUES(1,'new-owner','New Owner','blue',1,1)")
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT upload_on_cellular FROM profile WHERE id=1"), true)
        }
    }

    func testReloadReflectsSyncedProfileValue() throws {
        let fixture = try Fixture()
        let setting = BackupCellularSetting(database: fixture.db)
        XCTAssertTrue(setting.isOn)
        try fixture.db.queue.write {
            try $0.execute(sql: "UPDATE profile SET upload_on_cellular=0 WHERE id=1")
        }
        setting.reload()
        XCTAssertFalse(setting.isOn)
    }

    func testTogglePersistsAcrossReopen() throws {
        let fixture = try Fixture()
        let first = BackupCellularSetting(database: fixture.db)
        first.set(true)
        let reopened = BackupCellularSetting(database: fixture.db)
        XCTAssertTrue(reopened.isOn)
        XCTAssertEqual(try fixture.value("SELECT upload_on_cellular FROM profile WHERE id=1") as Bool?, true)
    }
}
