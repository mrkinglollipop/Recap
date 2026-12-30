import XCTest
import GRDB
@testable import Recap

final class SOCSettingsTests: XCTestCase {
    @MainActor func testCloudPhoneFallbackDefaultsOnAndCanBeTurnedOff() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = TranscriberSettings(defaults: defaults, keys: FakeProviderKeys())
        XCTAssertTrue(settings.cloudPhoneFallback)
        settings.cloudPhoneFallback = false
        XCTAssertFalse(TranscriberSettings(defaults: defaults, keys: FakeProviderKeys()).cloudPhoneFallback)
    }
    @MainActor func testDefaultDependsOnOpenRouterKeyAndExplicitChoiceSurvives() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = FakeProviderKeys()
        let local = TranscriberSettings(defaults: defaults, keys: keys)
        XCTAssertEqual(local.choice, .parakeet)
        XCTAssertEqual(local.phoneModel, .standard)
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        XCTAssertEqual(TranscriberSettings(defaults: defaults, keys: keys).choice, .cloud)
        local.refreshDefaultChoice(keys: keys)
        XCTAssertEqual(local.choice, .cloud)
        local.choice = .apple
        local.refreshDefaultChoice(keys: keys)
        XCTAssertEqual(local.choice, .apple)
        XCTAssertEqual(TranscriberSettings(defaults: defaults, keys: keys).choice, .apple)
    }
    @MainActor func testSelectingCloudFallbackDownloadsAndKeepsCloud() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = TranscriberSettings(defaults: defaults, keys: FakeProviderKeys())
        settings.choice = .cloud
        var cached: Set<ParakeetModel> = []
        settings.configureDownloads(cached: { cached.contains($0) }, fetch: { cached.insert($0) }, remove: { cached.remove($0) })
        await settings.selectPhoneModel(.ultra)
        XCTAssertEqual(settings.choice, .cloud)
        XCTAssertEqual(settings.phoneModel, .ultra)
        XCTAssertTrue(cached.contains(.ultra))
        settings.selectApple()
        XCTAssertTrue(settings.appleFallback)
        XCTAssertEqual(settings.choice, .cloud)
        settings.selectOnPhone()
        XCTAssertEqual(settings.choice, .apple)
        settings.choice = .cloud
        await settings.selectPhoneModel(.bark3Clean)
        XCTAssertFalse(settings.appleFallback)
        XCTAssertEqual(settings.choice, .cloud)
        XCTAssertEqual(TranscriberSettings(defaults: defaults, keys: FakeProviderKeys()).phoneModel, .bark3Clean)
    }
    @MainActor func testPeopleCountIncludesUniqueNamesAndAliasesButNotTopics() throws {
        let db = try RecapDatabase(path: ":memory:")
        let before = try TranscriptionSettingsScreen.peopleNameCount(db)
        try db.queue.write { db in
            try db.execute(sql: "INSERT INTO person(name,aliases) VALUES('Siobhan','[\"Shiv\",\" siobhan \"]')")
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named) VALUES(10,'Topic',1)")
        }
        XCTAssertEqual(try TranscriptionSettingsScreen.peopleNameCount(db), before + 2)
    }
    @MainActor func testProgressShowsPercentageAndMegabytes() {
        let record = ModelDownloadStore.Record(phase: .downloading, jobs: [
            .init(key: "test", url: URL(string: "https://example.com/model")!, path: "weights", size: 632_000_000, received: 265_440_000)
        ])
        XCTAssertEqual(TranscriptionSettingsScreen.progressLabel(record), "42% · 265 of 632 MB")
    }
}
