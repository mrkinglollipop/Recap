import XCTest
import GRDB
@testable import Recap

/// TGRP1: topic groups. The owner's own placements always win, nothing changes before the owner applies a proposal,
/// every change has Undo, and a topic made later is placed on the phone without an AI call.
final class TopicGroupsTests: XCTestCase {
    final class Fake: TopicSummaryClient {
        var requests: [StructuredRequest] = []
        var reply: ProviderJSON = .object([:])
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            requests.append(request)
            return StructuredResult(json: reply, usage: ProviderUsage(inputTokens: 900, outputTokens: 300),
                                    cost: ProviderCost(microUSD: 20_000, source: .provider), responseID: "gen-groups", outcome: .completed)
        }
    }
    private static let titles = ["Seed starting", "Herb garden", "Planter boxes", "Orion charging", "Orion dashboard",
                                 "Model P roof rack", "Pottery class", "Glaze mixing", "Credit card payoff"]
    private func world() throws -> (QueueFixture, PeopleTopicsStore, [String: Int64]) {
        let f = try QueueFixture()
        let store = PeopleTopicsStore(database: f.database, now: { f.now })
        var ids: [String: Int64] = [:]
        for title in Self.titles { ids[title] = try store.createTopic(title: title) }
        return (f, store, ids)
    }
    private func group(_ store: PeopleTopicsStore, _ id: Int64?) throws -> String? {
        try store.topic(XCTUnwrap(id))?.group
    }
    private func json(_ groups: [(String, [Int64])], merge: [[Int64]] = []) -> ProviderJSON {
        .object([
            "groups": .array(groups.map { .object(["name": .string($0.0), "topics": .array($0.1.map { .string(String($0)) })]) }),
            "merge": .array(merge.map { .object(["ids": .array($0.map { .string(String($0)) })]) })])
    }

    func testValidatedReplyPlacesEveryTopicOnceAndKeepsOwnerPlacements() throws {
        let reply = json([("Family", [1, 2, 99, 1]), ("family", [3]), ("Cars", [4, 2]), ("  ", [5])], merge: [[4, 6], [7], [4, 8]])
        let proposal = try XCTUnwrap(TopicGroupProposal.validated(reply, topics: [1, 2, 3, 4, 5, 6, 7, 8], fixed: [6: "Crafts"]))
        let placed = Dictionary(uniqueKeysWithValues: proposal.groups.flatMap { group in group.topics.map { ($0, group.name) } })
        XCTAssertEqual(placed.count, 8, "every topic sent is placed exactly once; unknown 99 is dropped")
        XCTAssertEqual(placed[1], "Family"); XCTAssertEqual(placed[2], "Family", "a topic listed twice stays in its first group")
        XCTAssertEqual(placed[3], "Family", "group names differing only in case are one group")
        XCTAssertEqual(placed[4], "Cars")
        XCTAssertEqual(placed[6], "Crafts", "the owner's placement wins over the reply")
        XCTAssertEqual(placed[5], "Other"); XCTAssertEqual(placed[7], "Other"); XCTAssertEqual(placed[8], "Other")
        XCTAssertEqual(proposal.groups.map(\.name), ["Cars", "Crafts", "Family", "Other"], "by name, Other last")
        XCTAssertEqual(proposal.merges, [[4, 6]], "a set needs two topics, and a topic is in one suggestion at most")
        XCTAssertNil(TopicGroupProposal.validated(json([("Family", [1, 2])]), topics: [1, 2], fixed: [:]), "one group organizes nothing")
    }

    func testApplyKeepsWhatTheOwnerMovedAndUndoPutsEverythingBack() throws {
        let (_, store, ids) = try world()
        let seedlings = try XCTUnwrap(ids["Seed starting"]), orion = try XCTUnwrap(ids["Orion charging"])
        let moved = try store.moveTopics([orion], toGroup: "  My   car ")
        XCTAssertEqual(try group(store, orion), "My car")
        let all = Self.titles.compactMap { ids[$0] }
        let undo = try store.applyGroups(TopicGroupProposal(groups: [.init(name: "Family", topics: all.filter { $0 != orion }),
                                                                     .init(name: "Cars", topics: [orion])], merges: []))
        XCTAssertEqual(try group(store, seedlings), "Family")
        XCTAssertEqual(try group(store, orion), "My car", "Reorganize never moves a topic the owner placed")
        try store.undo(undo)
        XCTAssertNil(try group(store, seedlings))
        XCTAssertEqual(try group(store, orion), "My car")
        try store.undo(moved)
        XCTAssertNil(try group(store, orion))
        XCTAssertEqual(try store.topicGroups(), [])
    }

    func testRenameLocksTheGroupAndJoinsAnExistingOne() throws {
        let (f, store, ids) = try world()
        let a = try XCTUnwrap(ids["Pottery class"]), b = try XCTUnwrap(ids["Glaze mixing"]), c = try XCTUnwrap(ids["Credit card payoff"])
        try store.applyGroups(TopicGroupProposal(groups: [.init(name: "Studio", topics: [a, b]), .init(name: "Money", topics: [c])], merges: []))
        let undo = try store.renameGroup("studio", to: "Crafts")
        XCTAssertEqual(try group(store, a), "Crafts"); XCTAssertEqual(try group(store, b), "Crafts")
        XCTAssertEqual(try f.count("SELECT count(*) FROM thread WHERE group_owner=1"), 2)
        try store.applyGroups(TopicGroupProposal(groups: [.init(name: "Money", topics: [a, b, c])], merges: []))
        XCTAssertEqual(try group(store, a), "Crafts", "a renamed group is the owner's")
        _ = try store.renameGroup("Money", to: "Crafts")
        XCTAssertEqual(try store.topicGroups(), ["Crafts"])
        XCTAssertThrowsError(try store.renameGroup("Crafts", to: "   "))
        try store.undo(undo)
        XCTAssertEqual(try f.count("SELECT count(*) FROM thread WHERE group_name='Studio' AND group_owner=0"), 2)
    }

    /// The placer embeds each title once and compares pairs by cosine distance (1 − cosine similarity,
    /// as documented by `NLDistanceType.cosine`) instead of embedding both titles on every comparison.
    func testPlacerEmbedsEachTitleOnceAndScoresByCosineDistance() throws {
        XCTAssertEqual(try XCTUnwrap(TopicGroupPlacer.cosineDistance([1, 0], [1, 0])), 0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(TopicGroupPlacer.cosineDistance([1, 0], [0, 1])), 1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(TopicGroupPlacer.cosineDistance([1, 0], [-1, 0])), 2, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(TopicGroupPlacer.cosineDistance([3, 4], [6, 8])), 0, accuracy: 1e-9, "length doesn't matter")
        XCTAssertNil(TopicGroupPlacer.cosineDistance([1, 0], [1, 0, 0]))
        XCTAssertNil(TopicGroupPlacer.cosineDistance([0, 0], [1, 0]))
        var asked: [String] = []
        let table: [String: [Double]] = ["orion charging": [1, 0], "orion software": [1, 0.1], "clay recycling": [0, 1]]
        let placer = TopicGroupPlacer.cached { asked.append($0); return table[$0] }
        let groups = ["Cars": ["orion charging"], "Studio": ["clay recycling"]]
        for _ in 0..<3 { XCTAssertEqual(placer.group(for: "orion software", among: groups), "Cars") }
        XCTAssertEqual(asked.sorted(), ["clay recycling", "orion charging", "orion software"], "each title is embedded once")
        XCTAssertNil(placer.distance("unknown", "orion software"), "a title with no vector scores nothing")
        XCTAssertEqual(placer.group(for: "unknown", among: groups), TopicGroups.other)
    }

    func testNewTopicIsPlacedOnThePhoneIntoTheGroupItReadsLike() throws {
        let (_, store, ids) = try world()
        XCTAssertEqual(try store.placeUngroupedTopics(using: TopicGroupPlacer { _, _ in 0 }), 0, "nothing is placed before the first Organize")
        let cars = ["Orion charging", "Orion dashboard", "Model P roof rack"].compactMap { ids[$0] }
        let rest = Self.titles.compactMap { ids[$0] }.filter { !cars.contains($0) }
        try store.applyGroups(TopicGroupProposal(groups: [.init(name: "Cars", topics: cars), .init(name: "Home", topics: rest)], merges: []))
        let software = try store.createTopic(title: "Orion software update")
        let odd = try store.createTopic(title: "Zebra crossing")
        let placer = TopicGroupPlacer { a, b in
            if a.hasPrefix("zebra") { return 1.9 }
            return a.hasPrefix("orion") == (b.hasPrefix("orion") || b.hasPrefix("model")) ? 0.2 : 0.9
        }
        XCTAssertEqual(try store.placeUngroupedTopics(using: placer), 2)
        XCTAssertEqual(try group(store, software), "Cars")
        XCTAssertEqual(try group(store, odd), "Other", "a topic like none of the groups waits in Other")
        XCTAssertEqual(try store.placeUngroupedTopics(using: placer), 0)
    }

    func testMergeAndItsUndoKeepTheMergedAwayTopicsGroup() throws {
        let (_, store, ids) = try world()
        let keep = try XCTUnwrap(ids["Orion charging"]), gone = try XCTUnwrap(ids["Orion dashboard"])
        _ = try store.moveTopics([gone], toGroup: "Cars")
        let undo = try store.mergeTopics(keep: keep, remove: gone)
        XCTAssertNil(try store.topic(gone))
        try store.undo(undo)
        XCTAssertEqual(try group(store, gone), "Cars")
    }

    func testOrganizeSendsTitlesAndOwnerGroupsOnceThenReusesTheReply() async throws {
        let (f, store, ids) = try world()
        let defaults = try AccountSettings(database: f.database)
        let fake = Fake()
        let orion = try XCTUnwrap(ids["Orion charging"])
        _ = try store.moveTopics([orion], toGroup: "Cars")
        let all = Self.titles.compactMap { ids[$0] }
        fake.reply = json([("Family", all.filter { $0 != orion }), ("Money", [orion])])
        let grouper = TopicGrouper(database: f.database, defaults: defaults, client: fake, now: { f.now })
        let proposal = try await grouper.proposal()
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertTrue(fake.requests[0].input.contains("Herb garden"))
        XCTAssertTrue(fake.requests[0].input.contains("\"fixed_group\":\"Cars\""))
        XCTAssertEqual(proposal.groups.first { $0.topics.contains(orion) }?.name, "Cars")
        XCTAssertNil(try group(store, ids["Herb garden"]), "nothing changes until the owner applies it")
        let again = try await grouper.proposal()
        XCTAssertEqual(again, proposal)
        XCTAssertEqual(fake.requests.count, 1, "the same topics again reuse the saved reply")
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt WHERE cost_microusd=20000"), 1)
    }

    func testMirrorDocumentCarriesTheTopicsGroupOnlyOnceItHasOne() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Jane: Buy seeds", 1_000, 2_000)])
        try f.extract(id, extraction(title: "Garden", threads: [("nt1", "Garden")], items: [XItem(text: "Plant lavender", thread: "nt1")]))
        func topic() throws -> [String: Any]? {
            let snapshot = try f.database.queue.read { try MirrorDocument.readAll($0, store: f.store) }
            let document = try XCTUnwrap(snapshot.documents[String(id)].flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            return (document["topics"] as? [[String: Any]])?.first
        }
        XCTAssertEqual(try topic()?["name"] as? String, "Garden")
        XCTAssertNil(try topic()?["group_name"], "an ungrouped topic sends no group, so older servers still accept it")
        let thread = try XCTUnwrap(try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM thread WHERE title='Garden'") })
        _ = try PeopleTopicsStore(database: f.database, now: { f.now }).moveTopics([thread], toGroup: "Home")
        XCTAssertEqual(try topic()?["group_name"] as? String, "Home")
    }

    func testOrganizeIsOfferedOnlyWhenWorthItAndADismissalHoldsUntilMorePileUp() {
        typealias S = TopicGroups.Suggestion
        XCTAssertNil(S.evaluate(groups: Array(repeating: nil, count: 11), dismissed: ""), "a short flat list isn't worth organizing")
        let first = S.evaluate(groups: Array(repeating: nil, count: 12), dismissed: "")
        XCTAssertEqual(first, S(grouped: false, count: 12))
        XCTAssertNil(S.evaluate(groups: Array(repeating: nil, count: 17), dismissed: "flat:12"), "dismissed stays away")
        XCTAssertNotNil(S.evaluate(groups: Array(repeating: nil, count: 18), dismissed: "flat:12"), "until six more topics pile up")
        let organized: [String?] = Array(repeating: "Family", count: 30) + Array(repeating: "Other", count: 4) + [nil]
        XCTAssertNil(S.evaluate(groups: organized, dismissed: ""), "a few waiting topics don't call for Reorganize")
        let piled = organized + [nil]
        XCTAssertEqual(S.evaluate(groups: piled, dismissed: "flat:12"), S(grouped: true, count: 6), "a dismissal before Organize says nothing after it")
        XCTAssertNil(S.evaluate(groups: piled, dismissed: "grouped:6"))
        XCTAssertEqual(S.lowered("grouped:6", to: S(grouped: true, count: 1)), "grouped:1", "after a Reorganize the next pile starts fresh")
        XCTAssertEqual(S.lowered("grouped:6", to: S(grouped: true, count: 9)), "grouped:6")
        XCTAssertNotNil(S.evaluate(groups: Array(repeating: "Family", count: 30) + Array(repeating: nil, count: 7), dismissed: "grouped:1"))
        XCTAssertEqual(S.evaluate(groups: Array(repeating: "Other", count: 20), dismissed: ""), S(grouped: false, count: 20),
                       "everything in Other is not organized yet")
    }

    func testOrganizeIsOffWithOnDeviceOnlyAndForAShortList() async throws {
        let f = try QueueFixture()
        let store = PeopleTopicsStore(database: f.database, now: { f.now })
        _ = try store.createTopic(title: "Deck")
        let defaults = try AccountSettings(database: f.database)
        let fake = Fake()
        let grouper = TopicGrouper(database: f.database, defaults: defaults, client: fake, now: { f.now })
        do { _ = try await grouper.proposal(); XCTFail("too few topics") } catch { XCTAssertEqual(error as? TopicGrouper.Failure, .tooFew) }
        defaults.set(true, forKey: "processing.onDeviceOnly")
        do { _ = try await grouper.proposal(); XCTFail("on-device only") } catch { XCTAssertEqual(error as? TopicGrouper.Failure, .disabled) }
        XCTAssertTrue(fake.requests.isEmpty)
    }
}
