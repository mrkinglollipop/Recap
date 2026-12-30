import XCTest
import GRDB
@testable import Recap

/// Quiet Today: only a finished recap that rated itself low with high or medium confidence folds, never a bookmarked, hidden,
/// ongoing or older (signal-less) one, and a lone quiet conversation stays a normal row.
final class QuietTodayTests: XCTestCase {
    private func card(_ id: String, quiet: Bool = true, bookmarked: Bool = false, gist: String? = "A short exchange.") -> RecapConversation {
        var card = RecapConversation(id: id, startMilliseconds: 0, endMilliseconds: 60_000, lines: [], conversationID: 1,
                                     aiTitle: "Title \(id)", aiGist: gist, bookmarked: bookmarked)
        card.quietSignal = quiet
        return card
    }

    func testFoldsOnlyClearNoise() {
        XCTAssertTrue(card("a").foldsAsQuiet)
        XCTAssertFalse(card("b", quiet: false).foldsAsQuiet, "no signal (older recaps) or not low/high never folds")
        XCTAssertFalse(card("c", bookmarked: true).foldsAsQuiet, "a bookmark always shows")
        XCTAssertFalse(card("d", gist: nil).foldsAsQuiet, "a recap still being written shows")
        var hidden = card("e"); hidden.isAmbient = true
        XCTAssertFalse(hidden.foldsAsQuiet)
        var open = card("f"); open.isOpen = true
        XCTAssertFalse(open.foldsAsQuiet)
        var rewriting = card("g"); rewriting.isRewriting = true
        XCTAssertFalse(rewriting.foldsAsQuiet)
    }

    func testSplitKeepsOrderAndNeedsTwo() {
        let rows = [card("1", quiet: false), card("2"), card("3", quiet: false), card("4")]
        let split = QuietConversations.split(rows)
        XCTAssertEqual(split.shown.map(\.id), ["1", "3"])
        XCTAssertEqual(split.quiet.map(\.id), ["2", "4"])
        XCTAssertEqual(QuietConversations.label(split.quiet.count), "2 quieter conversations")

        let lone = QuietConversations.split([card("1", quiet: false), card("2")])
        XCTAssertEqual(lone.shown.map(\.id), ["1", "2"])
        XCTAssertTrue(lone.quiet.isEmpty)

        let kept = QuietConversations.split(rows + [card("5")], keep: ["4"])
        XCTAssertEqual(kept.shown.map(\.id), ["1", "3", "4"], "the conversation open beside the list stays")
        XCTAssertEqual(kept.quiet.map(\.id), ["2", "5"])
    }

    /// The snapshot reads the signal from the stored layout: low with high or medium confidence; an unsure low, a
    /// missing or a broken layout never folds.
    func testSnapshotReadsTheStoredSignal() throws {
        let f = try QueueFixture()
        // Each runs past `RecapSignal.briefLength`, so only the rated signal decides (QT2's brief rule is tested below).
        // Lines 40 s apart, so the pause between them never closes the conversation (a 146 s gap split each in two), and
        // conversations 20 minutes apart, past `ConversationRules.hardGap`, so neighbours never join.
        func long(_ text: String, _ at: Int64) -> [(String, Int64, Int64)] {
            [(text, at, at + 4_000)] + (1...5).map { ("And more \($0)", at + Int64($0) * 40_000, at + Int64($0) * 40_000 + 4_000) }
        }
        let low = try f.conversation(long("Just a coffee order", t0))
        let fairly = try f.conversation(long("Hello there", t0 + 1_200_000))
        let unsure = try f.conversation(long("Passing by", t0 + 2_400_000))
        let older = try f.conversation(long("The contractor starts Monday", t0 + 3_600_000))
        let broken = try f.conversation(long("Another passing word", t0 + 4_800_000))
        for cid in [low, fairly, unsure, older, broken] { try f.extract(cid, extraction(title: "Title \(cid)", gist: "Gist \(cid)", items: [])) }
        try f.write { db in
            func set(_ cid: Int64, _ layout: String?) throws {
                try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout, String(cid)])
            }
            try set(low, #"{"groups":[],"signal":{"level":"low","confidence":"high"}}"#)
            try set(fairly, #"{"groups":[],"signal":{"level":"low","confidence":"medium"}}"#)
            try set(unsure, #"{"groups":[],"signal":{"level":"low","confidence":"low"}}"#)
            try set(older, #"{"groups":[]}"#)
            try set(broken, "not json")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-today-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cards = try TranscriptRepository(database: f.database, root: root, isFileOpen: { _ in false }).recapConversations()
        let quiet = Set(cards.filter(\.quietSignal).compactMap(\.conversationID))
        XCTAssertEqual(cards.filter { $0.conversationID != nil }.count, 5)
        XCTAssertEqual(quiet, [low, fairly], "a low with high or medium confidence folds; an unsure low, no signal or a broken layout never do")
    }

    /// QN1 (prompt 47): the expanded quiet group lists a quiet recap's open commitments, not ones marked done.
    func testQuietDetailsIncludeOnlyOpenCommitments() throws {
        let f = try QueueFixture()
        let cid = try f.conversation([("I'll send the forms", t0, t0 + 4_000)]
            + (1...5).map { ("And more \($0)", t0 + Int64($0) * 40_000, t0 + Int64($0) * 40_000 + 4_000) })
        try f.extract(cid, extraction(title: "Forms", gist: "Forms", items: [XItem(kind: "promise", text: "Send the forms."), XItem(text: "The office is cold.")]))
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                           arguments: [#"{"groups":[],"signal":{"level":"low","confidence":"high"}}"#, String(cid)])
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-today-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: f.database, root: root, isFileOpen: { _ in false })
        func details() throws -> [String] {
            try XCTUnwrap(try repository.recapConversations().first { $0.conversationID == cid }).quietDetails.map(\.text)
        }
        XCTAssertEqual(try details(), ["Send the forms."], "the commitment shows; a fact that is not a key detail does not")
        try f.write { db in try db.execute(sql: "UPDATE item SET follow_up_status='done' WHERE conversation_id=? AND kind='promise'", arguments: [cid]) }
        XCTAssertEqual(try details(), [])
    }

    /// QT2: a talk under three minutes that kept nothing (no key detail, no commitment) folds even when the recap rated
    /// it normal; one with a key detail or a commitment, one rated high, an older recap with no rating, and a longer talk
    /// rated normal never do.
    func testBriefTalkThatKeptNothingFolds() throws {
        let f = try QueueFixture()
        let empty = try f.conversation([("Down. Cross. Good girl.", t0, t0 + 4_000)])
        let keyed = try f.conversation([("The exhibit opens at noon", t0 + 600_000, t0 + 604_000)])
        let promised = try f.conversation([("I'll send the forms", t0 + 1_200_000, t0 + 1_204_000)])
        let high = try f.conversation([("We're moving in March", t0 + 1_800_000, t0 + 1_804_000)])
        let older = try f.conversation([("Passing word", t0 + 2_400_000, t0 + 2_404_000)])
        let long = try f.conversation([("Long talk", t0 + 3_000_000, t0 + 3_004_000)]
            + (1...5).map { ("Still going \($0)", t0 + 3_000_000 + Int64($0) * 40_000, t0 + 3_000_000 + Int64($0) * 40_000 + 4_000) })
        for cid in [empty, keyed, high, older, long] { try f.extract(cid, extraction(title: "Title \(cid)", gist: "Gist \(cid)", items: [])) }
        try f.extract(promised, extraction(title: "Forms", gist: "Forms", items: [XItem(kind: "promise", text: "Send the forms.")]))
        try f.write { db in
            func set(_ cid: Int64, _ layout: String?) throws {
                try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout, String(cid)])
            }
            let normal = #"{"groups":[],"signal":{"level":"normal","confidence":"medium"}}"#
            try set(empty, normal)
            try set(keyed, #"{"groups":[],"notes":{"u1":{"key":true,"type":"other"}},"signal":{"level":"normal","confidence":"medium"}}"#)
            try set(promised, normal)
            try set(high, #"{"groups":[],"signal":{"level":"high","confidence":"medium"}}"#)
            try set(older, #"{"groups":[]}"#)
            try set(long, normal)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-brief-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cards = try TranscriptRepository(database: f.database, root: root, isFileOpen: { _ in false }).recapConversations()
        XCTAssertEqual(Set(cards.filter(\.quietSignal).compactMap(\.conversationID)), [empty],
                       "only the brief talk that kept nothing folds")
    }

    /// When the quiet line is opened, each quiet conversation has its own tappable entry and details aren't repeated.
    func testExpandedQuietDetailsAreShownOnce() {
        func detail(_ uid: String, _ text: String) -> QuietConversations.Detail { .init(uid: uid, text: text) }
        var a = card("a"); a.quietDetails = [detail("u1", "The exhibit opens at noon."), detail("u2", "Pickup moved to 3 PM.")]
        var b = card("b"); b.quietDetails = [detail("u3", "Pickup moved to 3 PM."), detail("u4", "Owes $40 for the tickets."),
                                             detail("u5", "Parking is on level 2.")]
        let split = QuietConversations.split([card("x", quiet: false), a, b])
        let entries = QuietConversations.details(split.quiet)
        XCTAssertEqual(entries.map(\.conversation.id), ["a", "b"], "one entry per folded conversation, in order, each opening its own")
        XCTAssertEqual(entries.map(\.details), [["The exhibit opens at noon.", "Pickup moved to 3 PM."], ["Owes $40 for the tickets.", "Parking is on level 2."]],
                       "each conversation's details under it, a repeated line shown only once, none hidden by a cap")
        XCTAssertEqual(QuietConversations.details(split.quiet, shown: ["u1", "u2"]).map(\.details),
                       [[], ["Pickup moved to 3 PM.", "Owes $40 for the tickets.", "Parking is on level 2."]],
                       "what Things to Remember already shows is not repeated")
        XCTAssertEqual(QuietConversations.details([card("c"), card("d")]).map(\.conversation.id), ["c", "d"],
                       "a folded conversation with no key details still has its entry")
    }

    /// QTAP1: two quiet conversations with the same title both get a row when shown; a detail that only
    /// repeats a title shown above it is not listed again.
    func testEveryFoldedConversationKeepsItsEntry() {
        var a = card("a"); a.aiTitle = "Quick hello"
        var b = card("b"); b.aiTitle = "Quick hello"; b.quietDetails = [.init(uid: "u1", text: a.homeTitle), .init(uid: "u2", text: "")]
        let entries = QuietConversations.details([a, b])
        XCTAssertEqual(entries.map(\.conversation.id), ["a", "b"])
        XCTAssertEqual(entries.map(\.details), [[], []], "no empty line and no line that repeats a title above it")
    }
}
