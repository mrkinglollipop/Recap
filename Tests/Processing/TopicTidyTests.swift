import XCTest
import GRDB
@testable import Recap

final class TopicTidyTests: XCTestCase {
    private func json(_ merges: [(String, [Int64])]) -> ProviderJSON {
        .object(["merges": .array(merges.map { name, ids in
            .object(["name": .string(name), "ids": .array(ids.map { .string(String($0)) })])
        })])
    }

    func testSuggestionNeedsFortyMajorityAndHalfAgainAfterDismissal() {
        func offered(_ total: Int, short: Int, dismissed: String = "") -> Bool {
            let counts = (0..<total).map { $0 < short ? $0 % 2 : 2 }
            return TopicTidy.suggest(conversations: counts, dismissed: dismissed)
        }
        XCTAssertFalse(offered(39, short: 39))
        XCTAssertFalse(offered(40, short: 20))
        XCTAssertTrue(offered(40, short: 21))
        XCTAssertFalse(offered(59, short: 59, dismissed: "40"))
        XCTAssertTrue(offered(60, short: 31, dismissed: "40"))
        XCTAssertFalse(offered(61, short: 61, dismissed: "41"))
        XCTAssertTrue(offered(62, short: 62, dismissed: "41"))
    }

    func testValidationCleansNamesDropsUnknownAndRepeatedIDsAndKeepsOnlyRealRenames() throws {
        let topics = (1...5).map { TopicTidy.Topic(id: Int64($0), title: "Topic \($0)", ownerNamed: false, conversations: []) }
        let long = String(repeating: "é", count: 41)
        let reply = json([(" \n ", [1]), ("Topic 1", [1, 1]), ("  Garden\n  beds ", [2, 99, 1, 2]),
                          ("Other", [1, 2]), ("Films", [2, 3]), (long, [4]), ("Topic 5 ", [5])])
        let proposal = try XCTUnwrap(TopicTidy.validated(reply, topics: topics))
        XCTAssertEqual(proposal.merges.map(\.id), [[1, 2], [3], [4]])
        XCTAssertEqual(proposal.merges.map(\.name), ["Garden beds", "Films", String(long.prefix(40))])
        XCTAssertEqual(proposal.affected, 4)
        XCTAssertEqual(proposal.removed, 1)
        // Numeric ids (a model ignoring the string schema) still count.
        let numeric: ProviderJSON = .object(["merges": .array([.object(["name": .string("Both"), "ids": .array(topics.prefix(2).map { .number(Decimal($0.id)) })])])])
        XCTAssertEqual(TopicTidy.validated(numeric, topics: topics)?.merges.first?.topics.count, 2)
        XCTAssertNil(TopicTidy.validated(.object([:]), topics: topics))
    }

    func testKeeperFollowsLinkCountThenOwnerThenIDAndRespectsEditedName() throws {
        let topics: [TopicTidy.Topic] = [
            .init(id: 1, title: "Planting", ownerNamed: false, conversations: [1]),
            .init(id: 2, title: "My garden", ownerNamed: true, conversations: [1]),
            .init(id: 3, title: "Seeds", ownerNamed: true, conversations: [2]),
            .init(id: 4, title: "Raised beds", ownerNamed: false, conversations: [1, 2]),
            .init(id: 5, title: "Work", ownerNamed: true, conversations: [])
        ]
        let reply = json([("Garden", [3, 1, 4, 2]), ("Office", [5])])
        var proposal = try XCTUnwrap(TopicTidy.validated(reply, topics: topics))
        XCTAssertEqual(proposal.results, 1, "An owner-named singleton defaults to an unchanged name.")
        XCTAssertEqual(proposal.changes.first?.keep.id, 4)
        XCTAssertEqual(proposal.merges[0].conversationCount, 2)
        XCTAssertEqual(proposal.affected, 4)
        proposal.merges[0].excluded.insert(4)
        XCTAssertEqual(proposal.changes.first?.keep.id, 2)
        XCTAssertEqual(proposal.merges[0].name, "My garden")
        XCTAssertEqual(proposal.affected, 2)
        proposal.merges[0].name = "Kitchen garden"
        proposal.merges[0].excluded.insert(2)
        XCTAssertEqual(proposal.changes.first?.keep.id, 3)
        XCTAssertEqual(proposal.changes.first?.name, "Kitchen garden")
        proposal.merges[0].name = " "
        XCTAssertFalse(proposal.canApply)
        proposal.merges[0].name = "Kitchen garden"
        proposal.merges[0].included = false
        XCTAssertFalse(proposal.canApply)
        XCTAssertEqual(proposal.affected, 0)
        proposal.merges[0].included = true
        proposal.merges[0].excluded = [1, 2, 3, 4]
        XCTAssertFalse(proposal.canApply)
    }

    private struct World {
        let fixture: QueueFixture
        let store: PeopleTopicsStore
        let keep: Int64
        let remove: Int64
        let separate: Int64
        let rename: Int64
        let third: Int64

        init(onDisk: Bool = false) throws {
            let f = try QueueFixture(onDisk: onDisk)
            fixture = f
            let topics = PeopleTopicsStore(database: f.database, now: { f.now })
            store = topics
            // Both topics have two links and are owner named. Raised beds wins the ID tie.
            let beds = try topics.createTopic(title: "Raised beds")
            keep = beds
            let one = try f.conversation([("Check the soil", t0, t0 + 5_000)])
            let two = try f.conversation([("Choose a spot", t0 + 4_000_000, t0 + 4_005_000)])
            let three = try f.conversation([("Buy seeds", t0 + 8_000_000, t0 + 8_005_000)])
            third = three
            try f.extract(three, extraction(threads: [("nt1", "Seed catalog")], items: [XItem(text: "Pick seeds", thread: "nt1")]))
            let seeds = try XCTUnwrap(try topics.topics().first { $0.title == "Seed catalog" }?.id)
            remove = seeds
            try topics.renameTopic(id: seeds, to: "Spring seeds")
            try topics.add(conversation: one, toTopic: beds)
            try topics.add(conversation: two, toTopic: beds)
            try topics.add(conversation: two, toTopic: seeds)
            separate = try topics.createTopic(title: "Potting mix")
            let film = try topics.createTopic(title: "Film night")
            rename = film
            try topics.add(conversation: one, toTopic: film)
            try f.write { db in
                try db.execute(sql: "UPDATE thread SET owner_named=0 WHERE id=?", arguments: [film])
                try db.execute(sql: "INSERT INTO entity_block(kind,key) VALUES('topic','garden')")
            }
        }

        func snapshot(topics: [Int64]? = nil) throws -> TopicActionSnapshot {
            try fixture.database.queue.read { db in
                try TopicActionSnapshot.capture(db, topics: topics ?? [keep, remove, separate, rename], names: ["Garden", "Movies"])
            }
        }

        func assertUndoRefused() throws {
            let edited = try snapshot()
            XCTAssertThrowsError(try fixture.write { try store.undoTidy($0) }) {
                XCTAssertEqual($0 as? TopicTidy.Failure, .changed)
            }
            XCTAssertEqual(try snapshot(), edited)
            XCTAssertTrue(try store.hasTidyReceipt())
        }
    }

    private func review(_ world: World) throws -> TopicTidy.Proposal {
        let topics = try world.fixture.database.queue.read { try TopicTidy.input($0).topics }
        let reply = json([("Plants", [world.remove, world.separate, world.keep]), ("Movies", [world.rename])])
        var proposal = try XCTUnwrap(TopicTidy.validated(reply, topics: topics))
        proposal.merges[0].excluded.insert(world.separate)
        proposal.merges[0].name = "Garden"
        return proposal
    }

    func testApplyMovesLinksKeepsAliasesRenamesAndLeavesUncheckedTopicAlone() throws {
        let world = try World(), store = world.store
        let proposal = try review(world)
        let untouched = try store.topic(world.separate)
        XCTAssertEqual(proposal.merges[0].conversationCount, 3)
        XCTAssertEqual(proposal.removed, 1)
        XCTAssertEqual(proposal.affected, 3)
        XCTAssertEqual(proposal.results, 2)
        try world.fixture.write { try store.applyTidy($0, proposal: proposal) }
        let kept = try XCTUnwrap(try store.topic(world.keep))
        XCTAssertEqual(kept.title, "Garden")
        XCTAssertEqual(kept.conversations, 3)
        XCTAssertEqual(Set(kept.aliases), Set(["Raised beds", "Spring seeds", "Seed catalog"]))
        XCTAssertNil(try store.topic(world.remove))
        XCTAssertEqual(try store.topic(world.separate), untouched)
        XCTAssertEqual(try store.topic(world.rename)?.title, "Movies")
        XCTAssertEqual(try store.topic(world.rename)?.aliases, ["Film night"])
        XCTAssertEqual(try world.fixture.items(world.third).first?.threadID, world.keep)
        XCTAssertEqual(try store.topics(conversation: world.third), [world.keep])
        XCTAssertEqual(try world.fixture.count("SELECT count(*) FROM thread WHERE owner_named=1"), 3)
        XCTAssertTrue(try store.hasTidyReceipt())
    }

    func testMultipleRemovalsKeepOwnerTitleAndUndoAllLinks() throws {
        let world = try World()
        try world.store.add(conversation: world.third, toTopic: world.separate)
        let removed = [world.remove, world.separate]
        let before = try world.snapshot(topics: removed)
        let latest = try XCTUnwrap(try world.store.topic(world.remove)?.lastSeen)
        let topics = try world.fixture.database.queue.read { try TopicTidy.input($0).topics }
        let reply = json([("Plants", [world.remove, world.separate, world.keep])])
        let proposal = try XCTUnwrap(TopicTidy.validated(reply, topics: topics))
        XCTAssertEqual(proposal.affected, 2)
        XCTAssertEqual(proposal.results, 1)
        try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) }
        XCTAssertEqual(try world.store.topic(world.keep)?.title, "Raised beds")
        XCTAssertEqual(try world.store.topics(conversation: world.third), [world.keep])
        XCTAssertNil(try world.store.topic(world.remove))
        XCTAssertNil(try world.store.topic(world.separate))
        try world.fixture.write { try world.store.undoTidy($0) }
        XCTAssertEqual(try world.snapshot(topics: removed), before)
        XCTAssertEqual(try world.store.topics(conversation: world.third), removed.sorted())
        XCTAssertEqual(try world.store.topic(world.keep)?.lastSeen, latest)
    }

    func testUndoAfterRelaunchRestoresExactRowsEvenAfterSummaryRefresh() throws {
        let world = try World(onDisk: true), before = try world.snapshot()
        let proposal = try review(world)
        try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) }
        try world.fixture.reopen()
        let store = PeopleTopicsStore(database: world.fixture.database)
        XCTAssertTrue(try store.hasTidyReceipt())
        // The original last_seen must win if the current value is earlier.
        try world.fixture.write { try $0.execute(sql: "UPDATE thread SET topic_summary='Refreshed',summary_dirty=0,last_seen=? WHERE id=?", arguments: [t0, world.keep]) }
        try world.fixture.write { try store.undoTidy($0) }
        XCTAssertEqual(try world.snapshot(), before)
        XCTAssertFalse(try store.hasTidyReceipt())
        XCTAssertTrue(try world.fixture.rows("PRAGMA foreign_key_check").isEmpty)
    }

    func testUndoRestoresOriginalTopicsAndKeepsLaterRecapOnKeeper() throws {
        let world = try World(), store = world.store, fixture = world.fixture
        try store.renameTopic(id: world.keep, to: "Planters")
        try store.setPinned(id: world.remove, true)
        try store.moveTopics([world.remove], toGroup: "Backyard")
        let original = try XCTUnwrap(try store.topic(world.keep))
        let removed = try world.snapshot(topics: [world.remove])
        let proposal = try review(world)
        try fixture.write { try store.applyTidy($0, proposal: proposal) }

        let end = t0 + 12_005_000
        let later = try fixture.conversation([("Water the seedlings", end - 5_000, end)])
        try fixture.extract(later, extraction(threads: [("nt1", "Garden")], items: [XItem(text: "Water seedlings", thread: "nt1")]))
        try store.add(conversation: later, toTopic: world.keep)
        XCTAssertEqual(try store.topic(world.keep)?.lastSeen, end)

        try fixture.write { try store.undoTidy($0) }
        XCTAssertEqual(try world.snapshot(topics: [world.remove]), removed)
        XCTAssertEqual(try store.topics(conversation: world.third), [world.remove])
        let kept = try XCTUnwrap(try store.topic(world.keep))
        XCTAssertEqual(kept.title, original.title)
        XCTAssertEqual(kept.aliases, original.aliases)
        XCTAssertEqual(kept.pinned, original.pinned)
        XCTAssertEqual(kept.conversations, original.conversations + 1)
        XCTAssertEqual(kept.lastSeen, end)
        XCTAssertEqual(try store.topics(conversation: later), [world.keep])
        XCTAssertEqual(try fixture.items(later).first?.threadID, world.keep)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM topic_membership WHERE conversation_id=? AND thread_id=? AND state='in'", [later, world.keep]), 1)
        XCTAssertFalse(try store.hasTidyReceipt())
        XCTAssertTrue(try fixture.rows("PRAGMA foreign_key_check").isEmpty)
    }

    func testLaterEditBlocksEntireUndoAndRetainsReceipt() throws {
        let world = try World(), proposal = try review(world)
        try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) }
        try world.store.renameTopic(id: world.rename, to: "Cinema")
        try world.assertUndoRefused()
    }

    func testRenamingKeeperBlocksUndo() throws {
        let world = try World(), proposal = try review(world)
        try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) }
        try world.store.renameTopic(id: world.keep, to: "Kitchen garden")
        try world.assertUndoRefused()
    }

    func testRemovingMergedLinkBlocksUndo() throws {
        let world = try World(), proposal = try review(world)
        try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) }
        try world.store.remove(conversation: world.third, fromTopic: world.keep)
        try world.assertUndoRefused()
    }

    func testReusedRemovedIDIsNotALaterAddition() throws {
        let world = try World(), proposal = try review(world)
        try world.fixture.write { db in
            try world.store.applyTidy(db, proposal: proposal)
            try db.execute(sql: "INSERT INTO thread(id,title) VALUES(?,'New topic')", arguments: [world.remove])
        }
        try world.assertUndoRefused()
    }

    func testMissingRestoredMembershipRollsBackUndo() throws {
        let world = try World(), proposal = try review(world)
        try world.fixture.write { db in
            try world.store.applyTidy(db, proposal: proposal)
            try db.execute(sql: """
                CREATE TRIGGER omit_membership BEFORE INSERT ON topic_membership
                BEGIN SELECT RAISE(IGNORE); END
                """)
        }
        try world.assertUndoRefused()
    }

    func testNameConflictRollsBackEarlierMergeAndStaleReviewCannotApply() throws {
        let world = try World(), before = try world.snapshot()
        var proposal = try review(world)
        proposal.merges[1].name = "Potting mix"
        XCTAssertThrowsError(try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) })
        XCTAssertEqual(try world.snapshot(), before)
        XCTAssertFalse(try world.store.hasTidyReceipt())
        proposal.merges[1].name = "Movies"
        try world.store.renameTopic(id: world.keep, to: "New title")
        let edited = try world.snapshot()
        XCTAssertThrowsError(try world.fixture.write { try world.store.applyTidy($0, proposal: proposal) })
        XCTAssertEqual(try world.snapshot(), edited)
    }

    @MainActor func testUncheckedMergeAndReplacementReceiptUndoOnlyLatestTidy() async throws {
        let world = try World(), model = PeopleTopicsModel(database: world.fixture.database)
        var proposal = try review(world)
        proposal.merges[1].included = false
        try await model.applyTidy(proposal)
        XCTAssertEqual(model.toasts.current?.title, "Merged 2 topics into 1")
        XCTAssertTrue(model.canUndoTidy)
        XCTAssertEqual(try world.store.topic(world.rename)?.title, "Film night")
        let first = try world.snapshot()
        proposal.merges[0].included = false
        proposal.merges[1].included = true
        proposal.merges[1].name = "Film Night"
        try await model.applyTidy(proposal)
        XCTAssertEqual(try world.store.topic(world.rename)?.aliases, ["Film night"])
        await model.undoTidy()
        XCTAssertEqual(try world.snapshot(), first)
        XCTAssertFalse(model.canUndoTidy)
    }

    @MainActor func testClosingEditedReviewLeavesTopicsAndReceiptUntouched() async throws {
        let world = try World(), fake = TopicGroupsTests.Fake()
        let database = world.fixture.database
        let grouper = TopicGrouper(database: database, defaults: try AccountSettings(database: database), client: fake)
        let model = PeopleTopicsModel(database: database, grouper: grouper)
        fake.reply = json([("Plants", [world.remove, world.keep]), ("Movies", [world.rename])])
        let before = try world.snapshot()
        await model.tidyTopics()
        let original = try XCTUnwrap(model.tidyProposal)
        var draft = original
        draft.merges[0].name = "New name"
        draft.merges[1].included = false
        XCTAssertNotEqual(draft, original)
        model.tidyProposal = nil
        await model.tidyTopics()
        XCTAssertEqual(model.tidyProposal, original)
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(try world.snapshot(), before)
        XCTAssertFalse(try world.store.hasTidyReceipt())
    }

    func testRequestOmitsHiddenAndPrivateTopicsCachesAndAccountsForSpend() async throws {
        let f = try QueueFixture(), fake = TopicGroupsTests.Fake()
        let store = PeopleTopicsStore(database: f.database)
        let visible = try store.createTopic(title: "Spring planting")
        let hidden = try store.createTopic(title: "Hidden plans")
        let secret = try store.createTopic(title: "Private plans")
        try store.setHidden(id: hidden, true)
        try store.moveTopics([visible], toGroup: "Backyard")
        let one = try f.conversation([("Private discussion", t0, t0 + 5_000)])
        let two = try f.conversation([("Transcript only", t0 + 4_000_000, t0 + 4_005_000)])
        try store.add(conversation: one, toTopic: secret)
        try store.add(conversation: two, toTopic: visible)
        try f.write { db in
            try db.execute(sql: "UPDATE thread SET topic_summary='Seed schedule' WHERE id=?", arguments: [visible])
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('r',?,?,'noCloudAI',0)", arguments: [t0, t0 + 10_000])
        }
        let defaults = try AccountSettings(database: f.database)
        fake.reply = json([("Garden", [visible, hidden, secret])])
        let grouper = TopicGrouper(database: f.database, defaults: defaults, client: fake, now: { f.now })
        let proposal = try await TopicTidy.proposal(using: grouper)
        XCTAssertTrue(proposal.merges.isEmpty, "Only the owner-named topic is eligible, so there is no rename.")
        let request = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(request.effectiveOutputCap, 12_000)
        XCTAssertEqual(request.effectiveEffort, .medium)
        XCTAssertEqual(request.model, ConversationBuilder.JobSettings.forUse(.ideas, defaults: defaults).model)
        let input = try JSONDecoder().decode(ProviderJSON.self, from: Data(request.input.utf8))
        XCTAssertEqual(input, .object(["topics": .array([.object([
            "id": .string(String(visible)), "title": .string("Spring planting"), "summary": .string("Seed schedule"), "conversations": .number(1)
        ])])]))
        let again = try await TopicTidy.proposal(using: grouper)
        XCTAssertEqual(again, proposal)
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt WHERE cost_microusd=20000 AND input_tokens=900 AND output_tokens=300 AND ended_at IS NOT NULL"), 1)
        try store.createTopic(title: "Tools")
        _ = try await TopicTidy.proposal(using: grouper)
        XCTAssertEqual(fake.requests.count, 2)
    }

    func testOnDeviceOnlyAndAllowancePreventSendingOrOpeningAttempts() async throws {
        let f = try QueueFixture(), fake = TopicGroupsTests.Fake()
        let defaults = try AccountSettings(database: f.database)
        try PeopleTopicsStore(database: f.database).createTopic(title: "Garden")
        let grouper = TopicGrouper(database: f.database, defaults: defaults, client: fake, now: { f.now })
        defaults.set(true, forKey: "processing.onDeviceOnly")
        do { _ = try await TopicTidy.proposal(using: grouper); XCTFail("On-device only") }
        catch { XCTAssertEqual(error as? TopicGrouper.Failure, .disabled) }
        defaults.set(false, forKey: "processing.onDeviceOnly")
        SpendThreshold(defaults: defaults).set(100)
        try f.write { try $0.execute(sql: "INSERT INTO topic_summary_attempt(started_at,model,revision,cost_microusd,cost_source) VALUES(?,'fake',0,101,'provider')", arguments: [f.now]) }
        do { _ = try await TopicTidy.proposal(using: grouper); XCTFail("Over allowance") }
        catch { XCTAssertEqual(error as? TopicGrouper.Failure, .allowance) }
        XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt"), 0)
    }
}
