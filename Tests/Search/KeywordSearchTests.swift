import XCTest
import GRDB
@testable import Recap

/// Slice P16, core. Tests marked "ROW" are the P16 row's own list; the rest follow from the scope.
final class KeywordSearchTests: XCTestCase {
    private func fixture() throws -> SearchFixture { try SearchFixture() }
    private func texts(_ hits: [KeywordSearch.Hit]) -> [String] { hits.map(\.anchor.quote) }

    /// A fixture that has matching lines for the hostile inputs, so MATCH really runs.
    private func hostileFixture() throws -> SearchFixture {
        let f = try fixture()
        try f.chunk("cedar boards for the deck", f.t(0))
        try f.chunk("the cedars along the fence", f.t(300))
        try f.chunk("stay near the cedar or the pine and not the oak", f.t(600))
        try f.chunk("quote \"cedar\" (cedar) cedar:boards ^cedar +cedar -cedar", f.t(900))
        try f.chunk("title cedar", f.t(1200))
        try f.drain()
        return f
    }

    // MARK: ROW: hostile input

    /// ROW. Catches an FTS5 syntax error from owner input: every piece is quoted as a plain phrase, so operators,
    /// column filters, NUL (which ends an FTS5 string early) and huge inputs raise nothing, in all three entries.
    /// home1-audit: the stored generic title HOME1 hid on Home must not reappear as the search card's title.
    func testGenericStoredTitleIsNotASearchTitle() {
        XCTAssertNil(SearchTitle.summaryTitle(body: #"{"title":"Conversation","gist":"Trip."}"#))
        XCTAssertNil(SearchTitle.summaryTitle(body: #"{"title":" conversation \n"}"#))
        XCTAssertEqual(SearchTitle.summaryTitle(body: #"{"title":" Weekend plans "}"#), "Weekend plans")
    }
    func testHostileInputNeverRaisesInAnyEntry() throws {
        let f = try hostileFixture()
        let s = f.search
        let huge = String(repeating: "a", count: 10_000)
        let pieces = (0..<5_000).map { _ in "a" }.joined(separator: " ")
        let distinct = (0..<2_000).map { "x\($0)" }.joined(separator: " ")
        let inputs: [(String, owner: Bool)] = [
            ("\"", false), ("\"cedar\"", true), ("cedar*", true), ("*", false), ("-cedar", true), ("cedar -boards", true), ("NEAR", true),
            ("NEAR OR AND NOT", true), ("OR", true), ("AND", true), ("NOT", true), ("(", false), (")", false), ("(cedar)", true),
            ("cedar:boards", true), ("title:cedar", true), ("^cedar", true), ("+cedar", true), ("🙂", false), ("🙂 cedar", true),
            ("\u{0}", false), ("cedar\u{0}boards", true), ("ced\u{0}ar", false), ("", false), ("   \n\t ", false), (huge, false), (pieces, false),
            (distinct, false), ("\"\"\"", false), ("cedar \" boards", true), ("NEAR(cedar boards, 2)", false),
        ]
        for (input, expectOwnerHit) in inputs {
            let owner = try s.ownerSearch(input)
            XCTAssertEqual(!owner.groups.isEmpty, expectOwnerHit, "owner search for \(input.prefix(40).debugDescription)")
            let question = try s.lines(for: input, within: .everything, limit: nil)
            let terms = try s.lines(matchingAny: [input], within: .everything, limit: nil)
            XCTAssertNotNil(question as [KeywordSearch.Hit]?, "question entry returns an array")
            XCTAssertNotNil(terms as [KeywordSearch.Hit]?, "terms entry returns an array")
        }
        // The cases that must really hit, in the entries that take them as written.
        XCTAssertEqual(texts(try s.lines(for: "cedar\u{0}boards", within: .everything, limit: nil)).contains("cedar boards for the deck"), true)
        XCTAssertEqual(Set(texts(try s.lines(matchingAny: ["cedar\u{0}boards"], within: .everything, limit: nil))), ["cedar boards for the deck", "quote \"cedar\" (cedar) cedar:boards ^cedar +cedar -cedar"], "one phrase, so \"cedar:boards\" (two adjacent tokens) matches too")
        XCTAssertEqual(try s.lines(for: "NEAR OR AND NOT", within: .everything, limit: nil).count, 1)
        XCTAssertEqual(try s.lines(matchingAny: ["NEAR", "OR", "AND", "NOT"], within: .everything, limit: nil).count, 1)
    }

    /// ROW. Catches prefix matching or operator parsing creeping in: `cedar*` is the plain term cedar (it finds
    /// "cedar" and not a line with only "cedars"), and `title:cedar` is a phrase, not a column filter.
    func testInputIsAPlainTermNotAnOperator() throws {
        let f = try hostileFixture()
        let s = f.search
        let star = try s.ownerSearch("cedar*").groups.flatMap(\.hits).map(\.anchor.quote)
        XCTAssertTrue(star.contains("cedar boards for the deck"))
        XCTAssertFalse(star.contains("the cedars along the fence"), "no prefix matching")
        XCTAssertEqual(try s.ownerSearch("cedars").groups.flatMap(\.hits).map(\.anchor.quote), ["the cedars along the fence"])
        XCTAssertEqual(try s.ownerSearch("title:cedar").groups.flatMap(\.hits).map(\.anchor.quote), ["title cedar"],
                       "title:cedar is the phrase \"title cedar\"; it never reaches FTS5's column filter")
        XCTAssertTrue(try s.lines(for: "cedar*", within: .everything, limit: nil).allSatisfy { !$0.anchor.quote.contains("cedars along") })
        XCTAssertFalse(try s.lines(matchingAny: ["cedar*"], within: .everything, limit: nil).contains { $0.anchor.quote == "the cedars along the fence" })
    }

    /// ROW. Catches a slow or crashing quoting path: 2,000 seeded strings built from the hostile pieces, through
    /// all three entries, finish in under 5 s without a throw.
    func testSeededFuzzOfHostileStrings() throws {
        let f = try hostileFixture()
        let s = f.search
        let pieces = ["\"", "*", "-", "NEAR", "OR", "AND", "NOT", "(", ")", ":", "^", "+", "🙂", "\u{0}", " ", "  ", "cedar", "boards", "a", "title:", "\n", "é", "'", "NEAR(", "\"\"", "x"]
        var random = SeededRandom(state: 0xC0FFEE)
        let started = Date()
        for _ in 0..<2_000 {
            let input = (0..<(1 + random.below(14))).map { _ in pieces[random.below(pieces.count)] }.joined(separator: random.below(2) == 0 ? "" : " ")
            XCTAssertNoThrow(try s.ownerSearch(input), input.debugDescription)
            XCTAssertNoThrow(try s.lines(for: input, within: .everything, limit: 20), input.debugDescription)
            XCTAssertNoThrow(try s.lines(matchingAny: [input, "cedar"], within: .spans([.init(start: f.t(0), end: f.t(1000))]), limit: nil), input.debugDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// Catches the quoting rules: control characters become spaces, pieces without a letter or digit are dropped
    /// (an empty phrase would make the AND match nothing), quotes are doubled, nothing left means no query.
    func testOwnerMatchExpression() {
        XCTAssertEqual(KeywordSearch.ownerMatch("cedar boards"), "\"cedar\" AND \"boards\"")
        XCTAssertEqual(KeywordSearch.ownerMatch("a\"b"), "\"a\"\"b\"")
        XCTAssertEqual(KeywordSearch.ownerMatch("ce\u{0}dar 🙂 ---"), "\"ce\" AND \"dar\"")
        XCTAssertNil(KeywordSearch.ownerMatch(" \u{0} 🙂 * "))
        XCTAssertNil(KeywordSearch.ownerMatch(""))
        XCTAssertEqual(KeywordSearch.ownerMatch("a A a"), "\"a\"", "a repeated piece adds nothing to an AND")
    }

    // MARK: ROW: mapping to a conversation

    /// ROW. Catches a hit mapped to a merged row or to nothing: after a bridging chunk merges B into A, a hit in
    /// B's old span maps to A; a chunk the drain has not reached gives a nil conversation and is still returned.
    func testHitMapsToItsNonMergedConversation() throws {
        let f = try fixture()
        try f.chunk("alpha opening", f.t(0)); try f.chunk("gamma closing", f.t(200))
        try f.drain()
        let before = try f.conversationIDs()
        XCTAssertEqual(before.count, 2)
        XCTAssertEqual(try f.search.lines(for: "gamma", within: .everything, limit: nil).first?.conversationID, before[1])
        try f.chunk("bridge middle", f.t(100)); try f.drain()
        let after = try f.conversationIDs()
        XCTAssertEqual(after, [before[0]], "the bridging chunk merged B into A")
        let hit = try XCTUnwrap(f.search.lines(for: "gamma", within: .everything, limit: nil).first)
        XCTAssertEqual(hit.conversationID, before[0], "B's old span now maps to A")
        try f.chunk("pending zebra", f.t(9_000), announce: false)
        let pending = try f.search.lines(for: "zebra", within: .everything, limit: nil)
        XCTAssertEqual(pending.count, 1)
        XCTAssertNil(pending[0].conversationID, "not drained yet")
        XCTAssertNil(pending[0].importUID)
        let owner = try f.search.ownerSearch("zebra")
        XCTAssertEqual(owner.groups.map(\.kind), [.looseLine])
    }

    /// Catches a hit just past a conversation's end claiming it: a hit before the first conversation, or after
    /// the last one's end, has no conversation; a zero-length line at exactly the end is inside (end inclusive).
    func testConversationLookupBounds() throws {
        let f = try fixture()
        try f.chunk("inside line", f.t(0), f.t(10)); try f.drain()
        try f.chunk("late line", f.t(10) + 1, f.t(10) + 1, announce: false)
        try f.chunk("endpoint line", f.t(10), f.t(10), announce: false)
        let id = try XCTUnwrap(f.conversationIDs().first)
        XCTAssertEqual(try f.search.lines(for: "endpoint", within: .everything, limit: nil).first?.conversationID, id, "the end is inclusive for this lookup")
        XCTAssertNil(try f.search.lines(for: "late", within: .everything, limit: nil).first?.conversationID)
    }

    // MARK: ROW: forget

    /// ROW. Catches a forgotten line still searchable: after `forget` in a write transaction, a segment with no audio
    /// file loses the lines in the range from the index, and lines outside it are still found.
    func testForgottenLineIsNotFound() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, isFileOpen: { _ in false }, rewriteAfterCommit: false)
        let f = try SearchFixture(database: repository.database)
        try f.chunk("secret walnut plan", f.t(0), f.t(10)); try f.chunk("walnut shelf measurements", f.t(100), f.t(110))
        XCTAssertEqual(try f.search.lines(for: "walnut", within: .everything, limit: nil).count, 2)
        try repository.database.queue.write { db in try repository.forget(segmentID: 1, start: f.t(0), end: f.t(10) + 1, in: db) }
        let found = try f.search.lines(for: "walnut", within: .everything, limit: nil)
        XCTAssertEqual(texts(found), ["walnut shelf measurements"])
        XCTAssertEqual(try f.search.ownerSearch("secret").groups.count, 0)
        XCTAssertEqual(try f.search.ownerSearch("walnut").groups.count, 1)
    }

    // MARK: ROW: grouping

    /// ROW. Catches unstable order: groups come newest first by start, lines inside a group in time order, and
    /// each group carries its conversation id.
    func testResultsGroupByConversationInOrder() throws {
        let f = try fixture()
        for (i, base) in [0.0, 1_000, 2_000].enumerated() {
            try f.chunk("cedar second \(i)", f.t(base + 60)); try f.chunk("cedar first \(i)", f.t(base))
        }
        try f.drain()
        let ids = try f.conversationIDs()
        XCTAssertEqual(ids.count, 3)
        let result = try f.search.ownerSearch("cedar")
        XCTAssertFalse(result.moreExist)
        XCTAssertEqual(result.groups.map(\.conversationID), [ids[2], ids[1], ids[0]], "newest group first")
        XCTAssertEqual(result.groups.map(\.start), [f.t(2_000), f.t(1_000), f.t(0)])
        XCTAssertEqual(result.groups.map { $0.hits.map(\.anchor.quote) },
                       [["cedar first 2", "cedar second 2"], ["cedar first 1", "cedar second 1"], ["cedar first 0", "cedar second 0"]], "lines in time order")
        XCTAssertTrue(result.groups.allSatisfy { $0.kind == .conversation })
    }

    /// Catches a hidden ("Not a conversation", R173) pendant conversation leaking into the owner's search, where its card
    /// could not be opened because Home does not list it: hidden lines are left out unless Show Hidden asks for them,
    /// and an import whose own `ambient` is set is never hidden (C8).
    func testHiddenConversationLeavesOwnerSearchUnlessShowHidden() throws {
        let f = try fixture()
        try f.chunk("cedar shown talk", f.t(0)); try f.chunk("cedar hidden television", f.t(1_000))
        try f.drain()
        let ids = try f.conversationIDs()
        XCTAssertEqual(ids.count, 2)
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=?", arguments: [ids[1]])
        }
        let hiddenOut = try f.search.ownerSearch("cedar")
        XCTAssertEqual(hiddenOut.groups.map(\.conversationID), [ids[0]])
        XCTAssertEqual(hiddenOut.groups.flatMap(\.hits).map(\.anchor.quote), ["cedar shown talk"])
        XCTAssertEqual(try f.search.ownerSearch("television").groups.count, 0)
        let shown = try f.search.ownerSearch("cedar", includeHidden: true)
        XCTAssertEqual(shown.groups.map(\.conversationID), [ids[1], ids[0]], "Show Hidden searches them too")
    }

    /// ROW. Catches the 500-line cap reading oldest lines or hiding that more exist: 600 matches keep the newest 500
    /// and say more exist; exactly 500 says nothing is missing.
    func testCapKeepsTheNewestLinesAndReportsMore() throws {
        let f = try fixture()
        try f.database.queue.write { db in
            for i in 0..<600 { _ = try f.insertChunk(db, "cedar line \(i)", f.t(Double(i)), f.t(Double(i)) + 500, segment: 1, announce: true) }
        }
        try f.drain()
        let result = try f.search.ownerSearch("cedar")
        let quotes = result.groups.flatMap(\.hits).map(\.anchor.quote)
        XCTAssertEqual(quotes.count, 500)
        XCTAssertTrue(result.moreExist)
        XCTAssertTrue(quotes.contains("cedar line 599"))
        XCTAssertTrue(quotes.contains("cedar line 100"))
        XCTAssertFalse(quotes.contains("cedar line 99"), "the oldest lines are the ones dropped")
        let g = try fixture()
        try g.database.queue.write { db in
            for i in 0..<500 { _ = try g.insertChunk(db, "cedar line \(i)", g.t(Double(i)), g.t(Double(i)) + 500, segment: 1, announce: true) }
        }
        try g.drain()
        let exact = try g.search.ownerSearch("cedar")
        XCTAssertEqual(exact.groups.flatMap(\.hits).count, 500)
        XCTAssertFalse(exact.moreExist)
    }

    /// Audit 2 #21. Catches the scope (Bookmarked or Hidden, and leaving hidden out) applied after the 500-line cap:
    /// 600 newer matches outside the scope must not crowd out an older conversation inside it.
    func testScopeAppliesBeforeTheCap() throws {
        let f = try fixture()
        try f.chunk("cedar old bookmarked talk", f.t(0))
        try f.database.queue.write { db in
            for i in 0..<600 { _ = try f.insertChunk(db, "cedar line \(i)", f.t(Double(2_000 + i)), f.t(Double(2_000 + i)) + 500, segment: 1, announce: true) }
        }
        try f.drain()
        let ids = try f.conversationIDs(), newer = Set(ids.dropFirst())
        XCTAssertFalse(newer.isEmpty)
        XCTAssertFalse(try f.search.ownerSearch("cedar").groups.contains { $0.conversationID == ids[0] }, "the cap holds newer lines only")
        let bookmarked = try f.search.ownerSearch("cedar", only: [ids[0]])
        XCTAssertEqual(bookmarked.groups.map(\.conversationID), [ids[0]])
        XCTAssertEqual(bookmarked.groups.flatMap(\.hits).map(\.anchor.quote), ["cedar old bookmarked talk"])
        XCTAssertFalse(bookmarked.moreExist, "more-exist counts only lines in the scope")
        try f.database.queue.write { db in
            for id in newer { try db.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='media' WHERE id=?", arguments: [id]) }
        }
        let visible = try f.search.ownerSearch("cedar")
        XCTAssertEqual(visible.groups.map(\.conversationID), [ids[0]], "hidden matches don't crowd out shown ones")
        XCTAssertFalse(visible.moreExist)
        let hidden = try f.search.ownerSearch("cedar", includeHidden: true, only: newer)
        XCTAssertTrue(hidden.groups.allSatisfy { $0.conversationID.map(newer.contains) == true })
        XCTAssertTrue(hidden.moreExist)
    }

    // MARK: ROW: scoped retrieval

    /// ROW. Catches ranking that ignores rarity or is unstable: a line with the rarer question term ranks first, then
    /// the denser line, and the order is the same on every run.
    func testScopedRetrievalRanksByBM25AndIsStable() throws {
        let f = try fixture()
        for i in 0..<6 { try f.chunk("deck pine oak \(i)", f.t(Double(i) * 10)) }
        try f.chunk("deck deck deck oak", f.t(70))
        try f.chunk("gazebo pine oak maple", f.t(80))
        let first = try f.search.lines(for: "deck gazebo", within: .everything, limit: nil)
        XCTAssertEqual(first.count, 8)
        XCTAssertEqual(first[0].anchor.quote, "gazebo pine oak maple", "the rarer term outranks")
        XCTAssertEqual(first[1].anchor.quote, "deck deck deck oak", "more matches in a short line outrank a single match")
        for _ in 0..<5 { XCTAssertEqual(try f.search.lines(for: "deck gazebo", within: .everything, limit: nil), first) }
        let tied = try f.search.lines(for: "pine", within: .everything, limit: nil).map(\.anchor.start)
        XCTAssertEqual(tied, tied.sorted(), "equal scores fall back to start order")
    }

    /// ROW. Catches `limit` ignored or nil capped (R61): at most `limit`, every match for nil, nothing for 0 or less.
    func testLimitAndNilLimit() throws {
        let f = try fixture()
        for i in 0..<30 { try f.chunk("cedar \(i)", f.t(Double(i))) }
        XCTAssertEqual(try f.search.lines(for: "cedar", within: .everything, limit: 7).count, 7)
        XCTAssertEqual(try f.search.lines(for: "cedar", within: .everything, limit: nil).count, 30)
        XCTAssertEqual(try f.search.lines(for: "cedar", within: .everything, limit: 100).count, 30)
        XCTAssertTrue(try f.search.lines(for: "cedar", within: .everything, limit: 0).isEmpty)
        XCTAssertTrue(try f.search.lines(for: "cedar", within: .everything, limit: -3).isEmpty)
        XCTAssertTrue(try f.search.lines(matchingAny: ["cedar"], within: .everything, limit: 0).isEmpty)
        XCTAssertEqual(try f.search.lines(matchingAny: ["cedar"], within: .everything, limit: nil).count, 30)
    }

    /// ROW. Catches an off-by-one at a span edge at epoch magnitude (R101): a start exactly at the end is out,
    /// exactly at the start is in, and one millisecond either side behaves the same, through REAL seconds.
    func testSpanEdgesAtEpochMagnitude() throws {
        let f = try fixture()
        let start = f.t(100) + 123, end = f.t(200) + 456
        for (label, at) in [("before", start - 1), ("atstart", start), ("inside", start + 1_000), ("beforeend", end - 1), ("atend", end), ("afterend", end + 1)] {
            try f.chunk("cedar \(label)", at, at + 10)
        }
        let hits = try f.search.lines(for: "cedar", within: .spans([.init(start: start, end: end)]), limit: nil)
        XCTAssertEqual(Set(texts(hits)), ["cedar atstart", "cedar inside", "cedar beforeend"])
        let viaTerms = try f.search.lines(matchingAny: ["cedar"], within: .spans([.init(start: start, end: end)]), limit: nil)
        XCTAssertEqual(Set(texts(viaTerms)), Set(texts(hits)))
    }

    /// Catches duplicates and span-list limits: overlapping spans return a line once, an empty list or only empty
    /// spans return nothing, and 200 spans work.
    func testOverlappingEmptyAndManySpans() throws {
        let f = try fixture()
        for i in 0..<20 { try f.chunk("cedar \(i)", f.t(Double(i) * 100)) }
        let overlapping = KeywordSearch.Scope.spans([.init(start: f.t(0), end: f.t(1_000)), .init(start: f.t(500), end: f.t(1_500)), .init(start: f.t(0), end: f.t(1_000))])
        let hits = try f.search.lines(for: "cedar", within: overlapping, limit: nil)
        XCTAssertEqual(hits.count, 15, "lines at 0...1400 s, each once")
        XCTAssertEqual(Set(texts(hits)).count, hits.count)
        XCTAssertTrue(try f.search.lines(for: "cedar", within: .spans([]), limit: nil).isEmpty)
        XCTAssertTrue(try f.search.lines(for: "cedar", within: .spans([.init(start: 5, end: 5), .init(start: 9, end: 2)]), limit: nil).isEmpty)
        let many = KeywordSearch.Scope.spans((0..<200).map { .init(start: f.t(Double($0) * 10), end: f.t(Double($0) * 10 + 5)) })
        XCTAssertEqual(try f.search.lines(for: "cedar", within: many, limit: nil).count, 20)
        XCTAssertEqual(try f.search.lines(matchingAny: ["cedar"], within: many, limit: 3).count, 3)
    }

    /// Catches the `(_ db:)` overload reading a different view: inside a write transaction it sees that
    /// transaction's own uncommitted chunk, in both entries.
    func testDatabaseOverloadSeesTheTransactionsOwnChunk() throws {
        let f = try fixture()
        try f.database.queue.write { db in
            XCTAssertTrue(try f.search.lines(db, for: "pecan", within: .everything, limit: nil).isEmpty)
            _ = try f.insertChunk(db, "pecan pie recipe", f.t(0), f.t(5), segment: 1, announce: false)
            XCTAssertEqual(try f.search.lines(db, for: "pecan", within: .everything, limit: nil).count, 1)
            XCTAssertEqual(try f.search.lines(db, matchingAny: ["pecan"], within: .spans([.init(start: f.t(0), end: f.t(1))]), limit: 5).count, 1)
        }
    }

    // MARK: ROW: stop words; question splitting

    /// ROW. Catches stop words or short words reaching MATCH: a question of stop words only, or of words under
    /// three characters, returns nothing even though the lines exist.
    func testStopWordsOnlyAndShortWordsReturnNothing() throws {
        let f = try fixture()
        try f.chunk("what is the thing that you are doing to it", f.t(0)); try f.chunk("an ox is up to it", f.t(10))
        XCTAssertTrue(try f.search.lines(for: "What is the, and for you? THAT with this", within: .everything, limit: nil).isEmpty)
        XCTAssertTrue(try f.search.lines(for: "an ox is up to it", within: .everything, limit: nil).isEmpty)
        XCTAssertTrue(try f.search.lines(for: "42 of 7", within: .everything, limit: nil).isEmpty)
        XCTAssertTrue(try f.search.lines(for: "", within: .everything, limit: nil).isEmpty)
    }

    /// Catches the tokenizer split and the stems: "Dan's deck" searches "dan" and "deck"; "Don't forget the deck"
    /// searches "forget" and "deck" only; digits count towards the three; repeated words once.
    func testQuestionWordsFollowTheTokenizer() throws {
        XCTAssertEqual(KeywordSearch.questionWords("Dan's deck"), ["Dan", "deck"])
        XCTAssertEqual(KeywordSearch.questionWords("Don't forget the deck"), ["forget", "deck"])
        XCTAssertEqual(KeywordSearch.questionWords("isn't wasn't couldn't haven't"), [])
        XCTAssertEqual(KeywordSearch.questionWords("100 and 42 cedar CEDAR"), ["100", "cedar"])
        XCTAssertEqual(KeywordSearch.questionWords("well-known\u{0}rule"), ["well", "known", "rule"])
        XCTAssertEqual(KeywordSearch.questionWords("Café"), ["Café"])
        let f = try fixture()
        try f.chunk("Dan came by", f.t(0)); try f.chunk("the deck is stained", f.t(10)); try f.chunk("nothing here", f.t(20))
        XCTAssertEqual(Set(texts(try f.search.lines(for: "Dan's deck", within: .everything, limit: nil))), ["Dan came by", "the deck is stained"])
        try f.chunk("I don't know", f.t(30)); try f.chunk("forget the keys", f.t(40))
        XCTAssertEqual(Set(texts(try f.search.lines(for: "Don't forget the deck", within: .everything, limit: nil))), ["the deck is stained", "forget the keys"],
                       "\"don\" is a stem the apostrophe leaves behind, not a search word")
    }

    /// Fix 2, finding 2. Catches a mark that the index treats as a separator being kept inside a word: U+20DD (enclosing
    /// circle) separates, so "cedar⃝deck" is two OR terms (a line with only "cedar" is found), not one phrase.
    func testSeparatingMarkSplitsQuestionWordsAndRetrievesEitherSide() throws {
        XCTAssertEqual(KeywordSearch.questionWords("cedar\u{20DD}deck"), ["cedar", "deck"])
        XCTAssertEqual(KeywordSearch.questionMatch("cedar\u{20DD}deck"), "\"cedar\" OR \"deck\"")
        let f = try fixture()
        try f.chunk("only cedar here", f.t(0)); try f.chunk("only deck here", f.t(10)); try f.chunk("nothing else", f.t(20))
        XCTAssertEqual(Set(texts(try f.search.lines(for: "cedar\u{20DD}deck", within: .everything, limit: nil))), ["only cedar here", "only deck here"])
    }

    /// Fix 2, finding 2. Catches diacritics handled differently from the index: a decomposed accent inside a word stays in it
    /// and is folded away ("cafe\u{301}" finds "cafe" and "café"), an accent at the start of a token separates, and case folds.
    func testDiacriticsFollowTheIndex() throws {
        XCTAssertEqual(KeywordSearch.questionWords("cafe\u{301} deck"), ["cafe\u{301}", "deck"])
        XCTAssertEqual(KeywordSearch.questionWords("\u{301}abc"), ["abc"], "a diacritic cannot start a token")
        XCTAssertEqual(KeywordSearch.questionWords("Café CAFE cafe\u{301}"), ["Café"], "folded repeats count once")
        XCTAssertEqual(KeywordSearch.questionWords("Thé deck"), ["deck"], "an accented stop word is still a stop word")
        let f = try fixture()
        try f.chunk("the cafe was open", f.t(0)); try f.chunk("a café nearby", f.t(10)); try f.chunk("no match", f.t(20))
        XCTAssertEqual(Set(texts(try f.search.lines(for: "cafe\u{301}", within: .everything, limit: nil))), ["the cafe was open", "a café nearby"])
        XCTAssertEqual(Set(texts(try f.search.lines(for: "CAFÉ", within: .everything, limit: nil))), ["the cafe was open", "a café nearby"])
    }

    /// Fix 2, finding 2. Catches any drift from the index's own tokenizer: the words the app splits a text into equal the
    /// terms a scratch FTS5 table (default `unicode61`) reads from the same text, for a table of awkward strings and for
    /// every code point U+0300...U+0340 between letters and at the start of a token.
    func testWordSplitEqualsTheIndexTokenizer() throws {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            try db.execute(sql: "CREATE VIRTUAL TABLE scratch USING fts5(x)")
            try db.execute(sql: "CREATE VIRTUAL TABLE scratch_terms USING fts5vocab(scratch, 'row')")
        }
        func indexTerms(_ text: String) throws -> Set<String> {
            try database.queue.write { db in
                try db.execute(sql: "DELETE FROM scratch")
                try db.execute(sql: "INSERT INTO scratch(x) VALUES(?)", arguments: [text])
                return Set(try String.fetchAll(db, sql: "SELECT term FROM scratch_terms"))
            }
        }
        func appTerms(_ text: String) -> Set<String> {
            let words = KeywordSearch.words(in: text)
            // The ranges must also be well-formed and in order, since the bold highlight cuts the text with them.
            XCTAssertEqual(words.map(\.range), words.map(\.range).sorted { $0.lowerBound < $1.lowerBound })
            for word in words { XCTAssertFalse(text[word.range].isEmpty) }
            return Set(words.map(\.token))
        }
        var texts = ["cedar\u{20DD}deck", "Don't forget the deck", "x-ray 100% well-known", "cafe\u{301} Café CAFE", "\u{301}abc", "abc\u{334}def",
                     "emoji 🙂 mid🙂dle", "tab\there\u{0}nul", "snake_case.and/slashes", "ΑΒΓ δεζ", "日本語のテキスト", "\u{E000}private\u{E001}use",
                     "हिन्दी लेख", "ﻣﺮﺣﺒﺎ", "ǅ titlecase", "ⅷ roman ½ half ²", "a\u{200D}b zero\u{200B}width"]
        for code in 0x300...0x340 {
            let mark = String(UnicodeScalar(code)!)
            texts += ["a\(mark)b", "\(mark)ab", "ab\(mark)"]
        }
        for text in texts {
            XCTAssertEqual(appTerms(text), try indexTerms(text), "tokens of \(text.unicodeScalars.map { String($0.value, radix: 16) })")
        }
    }

    /// Catches the terms entry filtering: it keeps a short term and a stop word, takes a spaced term as one phrase, and
    /// drops a term with no letter or digit.
    func testTermsEntryKeepsShortTermsAndStopWords() throws {
        let f = try fixture()
        try f.chunk("the cat sat", f.t(0)); try f.chunk("ox cart", f.t(10)); try f.chunk("cat the sat", f.t(20)); try f.chunk("route 66 ahead", f.t(30))
        XCTAssertEqual(Set(texts(try f.search.lines(matchingAny: ["the"], within: .everything, limit: nil))), ["the cat sat", "cat the sat"])
        XCTAssertEqual(texts(try f.search.lines(matchingAny: ["ox"], within: .everything, limit: nil)), ["ox cart"])
        XCTAssertEqual(texts(try f.search.lines(matchingAny: ["cat sat"], within: .everything, limit: nil)), ["the cat sat"], "a spaced term is one phrase")
        XCTAssertEqual(texts(try f.search.lines(matchingAny: ["---", " ", "🙂", "66"], within: .everything, limit: nil)), ["route 66 ahead"])
        XCTAssertTrue(try f.search.lines(matchingAny: [], within: .everything, limit: nil).isEmpty)
        XCTAssertTrue(try f.search.lines(matchingAny: ["---", ""], within: .everything, limit: nil).isEmpty)
        XCTAssertEqual(KeywordSearch.termsMatch(["a\"b", " x\u{0}y "]), "\"a\"\"b\" OR \"x y\"")
    }

    // MARK: import lane

    /// Catches an import line mapped to an overlapping pendant conversation (R118), or three lines of one import
    /// becoming three cards: the import line has a nil conversation and its uid, and one group carries all three.
    func testImportLinesGroupAsOneCardAndNeverMapToAPendantConversation() throws {
        let f = try fixture()
        try f.chunk("pendant cedar talk", f.t(0), f.t(60)); try f.drain()
        let conversation = try XCTUnwrap(f.conversationIDs().first)
        let importID = try f.importLane(uid: "imp-1", recordedAt: f.t(10), duration: 3 * 3_600_000)
        for i in 0..<3 { try f.importChunk("imported cedar \(i)", f.t(20 + Double(i) * 10), importID: importID, segment: 50) }
        let hits = try f.search.lines(for: "cedar", within: .everything, limit: nil)
        let imported = hits.filter { $0.importUID != nil }
        XCTAssertEqual(imported.count, 3)
        XCTAssertTrue(imported.allSatisfy { $0.conversationID == nil && $0.importUID == "imp-1" })
        XCTAssertEqual(hits.first { $0.importUID == nil }?.conversationID, conversation)
        let result = try f.search.ownerSearch("cedar")
        XCTAssertEqual(result.groups.count, 2)
        let group = try XCTUnwrap(result.groups.first { $0.kind == .importFile })
        XCTAssertEqual(group.hits.count, 3)
        XCTAssertEqual(group.importUID, "imp-1")
        XCTAssertEqual(group.start, f.t(10)); XCTAssertEqual(group.end, f.t(10) + 3 * 3_600_000)
        XCTAssertTrue(group.showsLength); XCTAssertTrue(group.timeKnown)
        XCTAssertNil(group.placeName); XCTAssertNil(group.summaryTitle)
        XCTAssertEqual(group.firstLineText, "imported cedar 0")
        XCTAssertEqual(group.title, "imported cedar 0")
    }

    /// Catches a half-converted import leaking into any entry: lines of an import still converting or failed are
    /// never returned by the owner search, the question entry or the terms entry; ready ones are.
    func testUnreadyImportLinesAreNeverReturned() throws {
        let f = try fixture()
        let converting = try f.importLane(uid: "imp-c", state: "converting", recordedAt: f.t(0))
        let failed = try f.importLane(uid: "imp-f", state: "failed", recordedAt: f.t(0))
        let ready = try f.importLane(uid: "imp-r", recordedAt: f.t(0))
        try f.importChunk("hazel from converting", f.t(1), importID: converting, segment: 61)
        try f.importChunk("hazel from failed", f.t(2), importID: failed, segment: 62)
        try f.importChunk("hazel from ready", f.t(3), importID: ready, segment: 63)
        XCTAssertEqual(try f.search.ownerSearch("hazel").groups.flatMap(\.hits).map(\.anchor.quote), ["hazel from ready"])
        XCTAssertEqual(texts(try f.search.lines(for: "hazel", within: .everything, limit: nil)), ["hazel from ready"])
        XCTAssertEqual(texts(try f.search.lines(matchingAny: ["hazel"], within: .everything, limit: nil)), ["hazel from ready"])
        try f.database.queue.write { db in try f.search.lines(db, matchingAny: ["hazel"], within: .everything, limit: nil).forEach { XCTAssertEqual($0.importUID, "imp-r") } }
    }

    // MARK: card data

    /// Catches card data read wrongly: the title from a summary row, the fallback without one, a place label only when
    /// `place.name` is set, and the summary body read leniently.
    func testCardDataTitlePlaceAndFallback() throws {
        let f = try fixture()
        try f.chunk("Cedar deck plans. More words follow", f.t(0)); try f.chunk("Second cedar thing", f.t(1_000)); try f.chunk("Third cedar thing", f.t(2_000)); try f.chunk("Fourth cedar thing", f.t(3_000))
        try f.drain()
        let ids = try f.conversationIDs()
        try f.summary(ids[0], body: "{\"title\":\"Deck plans with Dan\",\"gist\":\"g\"}")
        try f.summary(ids[2], body: "{\"title\":42}")
        try f.summary(ids[3], body: "not json")
        try f.place(ids[0], name: "Back yard"); try f.place(ids[1], name: nil)
        let groups = try f.search.ownerSearch("cedar").groups
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.conversationID!, $0) })
        XCTAssertEqual(byID[ids[0]]?.title, "Deck plans with Dan")
        XCTAssertEqual(byID[ids[0]]?.placeName, "Back yard")
        XCTAssertNil(byID[ids[1]]?.summaryTitle); XCTAssertEqual(byID[ids[1]]?.title, "Second cedar thing")
        XCTAssertNil(byID[ids[1]]?.placeName, "a place with no name shows no label")
        XCTAssertNil(byID[ids[2]]?.placeName)
        XCTAssertEqual(byID[ids[2]]?.title, "Third cedar thing", "a non-string title counts as none")
        XCTAssertEqual(byID[ids[3]]?.title, "Fourth cedar thing", "an unreadable body counts as none")
        XCTAssertNotNil(byID[ids[0]]?.day)
    }

    /// Catches the fallback title drawing on the wrong lines: it uses the conversation's earliest line even when that
    /// line is not a hit, and ignores an overlapping import chunk that starts earlier.
    func testFallbackTitleUsesEarliestPendantLineNotAnOverlappingImport() throws {
        let f = try fixture()
        try f.chunk("Opening remarks about nothing", f.t(100), f.t(110)); try f.chunk("cedar mention later", f.t(130), f.t(140)); try f.drain()
        let importID = try f.importLane(uid: "imp-x", recordedAt: f.t(0))
        try f.importChunk("Earlier import words", f.t(50), f.t(60), importID: importID, segment: 70)
        let group = try XCTUnwrap(f.search.ownerSearch("cedar").groups.first { $0.kind == .conversation })
        XCTAssertEqual(group.firstLineText, "Opening remarks about nothing")
        XCTAssertEqual(group.title, "Opening remarks about nothing")
        XCTAssertEqual(group.hits.map(\.anchor.quote), ["cedar mention later"])
    }

    /// Catches an import with an unknown time or zero duration showing a clock or a length it does not have.
    func testImportCardTimeUnknownAndNoLength() throws {
        let f = try fixture()
        let importID = try f.importLane(uid: "imp-u", recordedAt: f.t(0), duration: 0, timeKnown: false)
        try f.importChunk("Wild boar sighting", f.t(30), importID: importID, segment: 80)
        let group = try XCTUnwrap(f.search.ownerSearch("boar").groups.first)
        XCTAssertFalse(group.timeKnown); XCTAssertFalse(group.showsLength)
        XCTAssertEqual(SearchPresentation.meta(for: group), "Time unknown · Added from a file")
        XCTAssertEqual(SearchPresentation.lineTime(group.hits[0], in: group), "0:30")
    }
}
