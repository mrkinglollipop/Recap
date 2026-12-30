import XCTest
import GRDB
@testable import Recap

/// Slice P16, screen side: titles, bold words, opening a hit, the model and the sample mode.
@MainActor
final class SearchScreenTests: XCTestCase {
    private func line(_ id: Int64, segment: Int64 = 1, start: Double, end: Double? = nil, text: String = "line", importID: Int64? = nil) -> TranscriptChunk {
        TranscriptChunk(id: id, segmentID: segment, start: start, end: end ?? start + 5, text: text, audioPath: "", importID: importID)
    }
    private func home(_ id: String, _ lines: [TranscriptChunk], start: Int64? = nil, end: Int64? = nil, importID: Int64? = nil) -> RecapConversation {
        let s = start ?? Int64((lines.first!.start * 1000).rounded())
        let e = end ?? Int64((lines.map(\.end).max()! * 1000).rounded())
        return RecapConversation(id: id, startMilliseconds: s, endMilliseconds: e, lines: lines, importID: importID)
    }

    // MARK: title, count, bold

    /// Catches the card title rule drifting from Home's: a long first sentence is cut at 39 with "…", a first word of exactly 40
    /// characters stays whole, text up to the first sentence mark only, and an empty result becomes the time.
    func testFallbackTitleRule() {
        let ms: Int64 = 1_780_000_000_000
        let long = "This is a very long first sentence that keeps going well past the limit of the title. Second."
        let title = SearchTitle.fallback(firstLine: long, startMilliseconds: ms)
        XCTAssertEqual(title, "This is a very long first sentence…", "clipped at 39 on a word boundary, as Home does")
        XCTAssertLessThanOrEqual(title.count, 40)
        let forty = String(repeating: "a", count: 40)
        XCTAssertEqual(SearchTitle.fallback(firstLine: forty + " more words", startMilliseconds: ms), forty + "…", "a first word of exactly 40 is kept whole, with the mark for the cut words")
        XCTAssertEqual(SearchTitle.fallback(firstLine: forty, startMilliseconds: ms), forty)
        XCTAssertEqual(SearchTitle.fallback(firstLine: "Short one. Then more", startMilliseconds: ms), "Short one")
        XCTAssertEqual(SearchTitle.fallback(firstLine: "Stop! Really", startMilliseconds: ms), "Stop")
        let time = Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(SearchTitle.fallback(firstLine: ".starts with a stop", startMilliseconds: ms), "Conversation at \(time)")
        XCTAssertEqual(SearchTitle.fallback(firstLine: "   ", startMilliseconds: ms), "Conversation at \(time)")
        XCTAssertEqual(SearchTitle.fallback(firstLine: "", startMilliseconds: ms, timeKnown: false), "Conversation")
    }

    /// An unwritten Home card deliberately shows its processing state; search keeps the
    /// transcript-derived fallback so a result remains identifiable before its recap exists.
    func testUnwrittenHomeUsesCurrentLabelWhileSearchKeepsFallbackTitle() {
        let texts = ["Cedar boards, not composite; stairs widened to five feet; the cedar gets sealed in spring.", "Quick note", "If we go cedar we're looking at around forty-eight hundred for the boards. Composite"]
        for text in texts {
            let homeCard = RecapConversation(id: "x", startMilliseconds: 0, endMilliseconds: 1, lines: [line(1, start: 0, text: text)])
            XCTAssertEqual(homeCard.title, "Writing recap…")
            XCTAssertFalse(SearchTitle.fallback(firstLine: text, startMilliseconds: 0).isEmpty)
        }
    }

    /// Catches the count line wording: plural, singular and none.
    func testCountLine() {
        XCTAssertEqual(SearchPresentation.countLine(groups: 2, query: "cedar"), "2 recaps mention \"cedar\"")
        XCTAssertEqual(SearchPresentation.countLine(groups: 1, query: "cedar"), "1 recap mentions \"cedar\"")
        XCTAssertEqual(SearchPresentation.countLine(groups: 0, query: "cedar"), "No recaps mention \"cedar\"")
    }

    /// Catches bold on the wrong words: whole words of the query, case and diacritics ignored, not part of a longer word.
    func testBoldMatching() {
        let text = "Cedar boards from the Café, cedars too, DAN's deck"
        func hits(_ query: String) -> [String] { SearchPresentation.matchRanges(in: text, query: query).map { String(text[$0]) } }
        XCTAssertEqual(hits("cedar"), ["Cedar"])
        XCTAssertEqual(hits("CEDAR boards"), ["Cedar", "boards"])
        XCTAssertEqual(hits("cafe"), ["Café"])
        XCTAssertEqual(hits("dan's"), ["DAN", "s"])
        XCTAssertEqual(hits("\"cedar*\" -deck"), ["Cedar", "deck"])
        XCTAssertEqual(hits("zzz"), [])
        XCTAssertEqual(hits("   "), [])
        var bold = 0
        for run in SearchPresentation.highlighted(text, query: "cedar boards").runs where run.inlinePresentationIntent == .stronglyEmphasized { bold += 1 }
        XCTAssertEqual(bold, 2)
    }

    // MARK: opening a hit

    /// Catches a hit opening the wrong recap, or nothing: two Home recaps with a line each open their own, a line in
    /// neither is nil, and a line only time-inside a recap still opens it.
    func testOpenFindsTheHomeConversationHoldingTheLine() {
        let a = home("text-1", [line(1, segment: 1, start: 1_000), line(2, segment: 1, start: 1_030)])
        let b = home("text-3", [line(3, segment: 2, start: 5_000), line(4, segment: 2, start: 5_040)])
        let all = [a, b]
        XCTAssertEqual(SearchOpening.conversation(segmentID: 1, startMilliseconds: 1_030_000, importUID: nil, in: all)?.id, "text-1")
        XCTAssertEqual(SearchOpening.conversation(segmentID: 2, startMilliseconds: 5_040_000, importUID: nil, in: all)?.id, "text-3")
        XCTAssertNil(SearchOpening.conversation(segmentID: 9, startMilliseconds: 9_000_000, importUID: nil, in: all))
        XCTAssertEqual(SearchOpening.conversation(segmentID: 7, startMilliseconds: 1_010_000, importUID: nil, in: all)?.id, "text-1", "by time when no card holds that segment")
    }

    /// Catches a nil id reaching `reconcile` (it would return nil at once, hiding every time match): a line that no card
    /// holds by segment still opens by time, and a line before every card is nil.
    func testOpenNeverPassesANilIDToReconcile() {
        let a = home("text-1", [line(1, start: 1_000)], start: 1_000_000, end: 1_100_000)
        XCTAssertNotNil(SearchOpening.conversation(segmentID: 99, startMilliseconds: 1_050_000, importUID: nil, in: [a]))
        XCTAssertNil(SearchOpening.conversation(segmentID: 99, startMilliseconds: 500_000, importUID: nil, in: [a]))
        XCTAssertNil(SearchOpening.conversation(segmentID: 99, startMilliseconds: 1_050_000, importUID: nil, in: []))
    }

    /// Catches R118 broken at the opening step: an import hit whose time overlaps a pendant Home recap opens the
    /// `import-<uid>` card, never the pendant one, and is nil when that card is missing.
    func testImportHitOpensItsOwnCardNeverAnOverlappingPendantOne() {
        let pendant = home("text-1", [line(1, segment: 1, start: 1_000)], start: 1_000_000, end: 1_200_000)
        let imported = home("import-imp-1", [line(2, segment: 5, start: 1_050, importID: 9)], start: 900_000, end: 1_300_000, importID: 9)
        XCTAssertEqual(SearchOpening.conversation(segmentID: 5, startMilliseconds: 1_050_000, importUID: "imp-1", in: [pendant, imported])?.id, "import-imp-1")
        XCTAssertNil(SearchOpening.conversation(segmentID: 5, startMilliseconds: 1_050_000, importUID: "imp-1", in: [pendant]), "never the overlapping pendant recap")
        XCTAssertNil(SearchOpening.conversation(segmentID: 1, startMilliseconds: 1_000_000, importUID: "imp-2", in: [pendant, imported]), "a different import is not this one")
    }

    /// Catches a zero-length last line at a card's end opening nothing: the half-open time match excludes the end instant,
    /// so the segment-and-start match must find it.
    func testZeroLengthLastLineAtTheEndStillOpensItsConversation() {
        let a = home("text-1", [line(1, start: 1_000, end: 1_010), line(2, start: 1_010, end: 1_010, text: "last")])
        XCTAssertEqual(a.endMilliseconds, 1_010_000)
        XCTAssertEqual(SearchOpening.conversation(segmentID: 1, startMilliseconds: 1_010_000, importUID: nil, in: [a])?.id, "text-1")
        XCTAssertNil(RecapSelection.reconcile(id: "search", span: .init(start: 1_010_000, end: 1_010_000), in: [home("text-1", [line(1, start: 1_000, end: 1_010)])]),
                     "without the line, the time match alone excludes the end instant")
    }

    /// Catches a focus that marks the wrong line: segment and start win, the start alone is the fallback, and no focus marks none.
    func testFocusedLineResolution() {
        let lines = [line(1, segment: 1, start: 10), line(2, segment: 2, start: 10), line(3, segment: 1, start: 20)]
        XCTAssertEqual(SearchOpening.focusedLine(in: lines, focus: RecapLineFocus(segmentID: 2, startMilliseconds: 10_000)), 2)
        XCTAssertEqual(SearchOpening.focusedLine(in: lines, focus: RecapLineFocus(segmentID: 1, startMilliseconds: 20_000)), 3)
        XCTAssertEqual(SearchOpening.focusedLine(in: lines, focus: RecapLineFocus(segmentID: 9, startMilliseconds: 10_000)), 1, "the start alone when no segment matches")
        XCTAssertNil(SearchOpening.focusedLine(in: lines, focus: RecapLineFocus(segmentID: 1, startMilliseconds: 99_000)))
        XCTAssertNil(SearchOpening.focusedLine(in: lines, focus: nil))
    }

    /// Fix 1, findings 1 and 3. Catches a second open of the same hit being a no-op: the recap restarts its scroll when its
    /// focus value changes, so two opens of one hit must carry different values, and one open compares equal to itself.
    func testOpeningTheSameHitTwiceGivesDifferentFocuses() {
        let first = RecapLineFocus(segmentID: 4, startMilliseconds: 9_000, request: 1)
        let second = RecapLineFocus(segmentID: 4, startMilliseconds: 9_000, request: 2)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first, RecapLineFocus(segmentID: 4, startMilliseconds: 9_000, request: 1))
        let lines = [line(1, segment: 4, start: 9)]
        XCTAssertEqual(SearchOpening.focusedLine(in: lines, focus: first), SearchOpening.focusedLine(in: lines, focus: second), "both resolve to the same line")
    }

    /// Fix 1, finding 4. Catches a list refresh dropping the line a search just opened: the focus stays while the same recap
    /// stays selected, and goes when the selection changes id or is dropped.
    func testFocusSurvivesARefreshOfTheSameRecapOnly() {
        let focus = RecapLineFocus(segmentID: 4, startMilliseconds: 9_000, request: 3)
        XCTAssertEqual(SearchOpening.focusAfterSync(focus, previousID: "text-1", currentID: "text-1"), focus)
        XCTAssertNil(SearchOpening.focusAfterSync(focus, previousID: "audio-1", currentID: "text-1"), "the selection moved to another id")
        XCTAssertNil(SearchOpening.focusAfterSync(focus, previousID: "text-1", currentID: nil), "the selection was dropped")
        XCTAssertNil(SearchOpening.focusAfterSync(nil, previousID: "text-1", currentID: "text-1"))
    }

    /// Fix 1, finding 3. Catches the focus mark hiding the playback highlight: the playing line wins over the marked one, a
    /// line that is neither is plain, so at most one line carries the selected look.
    func testPlayingLineWinsOverTheMarkedLine() {
        XCTAssertEqual(RecapLineEmphasis.of(isPlaying: true, isMarked: true), .playing)
        XCTAssertEqual(RecapLineEmphasis.of(isPlaying: false, isMarked: true), .marked)
        XCTAssertEqual(RecapLineEmphasis.of(isPlaying: true, isMarked: false), .playing)
        XCTAssertEqual(RecapLineEmphasis.of(isPlaying: false, isMarked: false), .none)
    }

    /// Fix 1, rendered proof path. Catches the DEBUG open-a-hit flag picking the wrong line: hits are numbered in card order
    /// (newest card first, lines in time order), and each resolves to its Home recap.
    func testModelHitAtIndexFollowsCardOrder() async throws {
        let sample = RecapSampleDay.conversations()
        let model = SearchModel(search: try SearchLaunch.makeSampleSearch(conversations: sample), debounce: .zero)
        XCTAssertNil(model.hit(at: 0), "no results yet")
        model.setQuery("cedar"); await model.settle()
        func home(_ index: Int) -> String? {
            model.hit(at: index).flatMap { SearchOpening.conversation(segmentID: $0.anchor.segmentID, startMilliseconds: $0.anchor.start, importUID: $0.importUID, in: sample)?.id }
        }
        XCTAssertEqual([home(0), home(1), home(2), home(3)], ["sample-4", "sample-4", "sample-5", "sample-5"])
        XCTAssertNil(model.hit(at: 4)); XCTAssertNil(model.hit(at: -1))
    }

    // MARK: the model

    private func model(debounce: Duration = .zero, run: (@Sendable (String) throws -> OwnerSearchResult)? = nil) throws -> SearchModel {
        SearchModel(search: KeywordSearch(database: try RecapDatabase(path: ":memory:")), debounce: debounce, run: run)
    }

    /// ROW. Catches a search field that does anything but search: the model is built from a `KeywordSearch` alone, submit runs
    /// a search at once (even with a long debounce), and a result lands in `outcome`.
    func testSubmitRunsASearchAndTheModelNeedsOnlyKeywordSearch() async throws {
        let f = try SearchFixture()
        try f.chunk("cedar boards", f.t(0)); try f.drain()
        let model = SearchModel(search: f.search, debounce: .seconds(30))
        model.setQuery("cedar")
        model.submit()
        await model.settle()
        XCTAssertEqual(model.outcome?.query, "cedar")
        XCTAssertEqual(model.outcome?.result.groups.count, 1)
        XCTAssertFalse(model.failed)
        model.setQuery("")
        XCTAssertNil(model.outcome, "clearing the field clears the results")
    }

    /// Catches results going stale after the library changes: Home bumps the submit request when its conversations change,
    /// and a submit of the same query re-reads the database, so a forgotten line leaves the open results.
    func testResubmitAfterForgetDropsTheForgottenLine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, isFileOpen: { _ in false }, rewriteAfterCommit: false)
        let f = try SearchFixture(database: repository.database)
        try f.chunk("secret walnut plan", f.t(0), f.t(10)); try f.chunk("walnut shelf", f.t(100), f.t(110))
        let model = SearchModel(search: f.search, debounce: .zero)
        model.setQuery("walnut"); await model.settle()
        XCTAssertEqual(model.outcome?.result.groups.flatMap(\.hits).count, 2)
        try await repository.database.queue.write { db in try repository.forget(segmentID: 1, start: f.t(0), end: f.t(10) + 1, in: db) }
        model.submit(); await model.settle()
        XCTAssertEqual(model.outcome?.result.groups.flatMap(\.hits).map(\.anchor.quote), ["walnut shelf"])
    }

    /// ROW. Catches the search field reaching the question feature: no file under `App/Search/` contains the word, matched
    /// case-sensitively as a whole word.
    func testNoQuestionPathInTheSearchSources() throws {
        let directory = RepoFile.url("App/Search")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 3, "the sources were found")
        let pattern = try NSRegularExpression(pattern: "\\bAsk\\b")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(pattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)), 0, file.lastPathComponent)
        }
    }

    /// Catches a stale result replacing a newer query's: the first run sleeps, a newer query cancels it, and the older result
    /// never lands even after it finishes.
    func testNewerQueryCancelsTheOlderOne() async throws {
        let log = CallLog()
        let model = try model { text in
            log.add(text)
            if text == "slow" { Thread.sleep(forTimeInterval: 0.4) }
            return OwnerSearchResult(groups: [], moreExist: text == "slow")
        }
        model.setQuery("slow")
        try await Task.sleep(for: .milliseconds(100))
        model.setQuery("fast")
        await model.settle()
        XCTAssertEqual(model.outcome?.query, "fast")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(model.outcome?.query, "fast", "the older search finished later and was dropped")
        XCTAssertEqual(model.outcome?.result.moreExist, false)
    }

    /// Fix 2, finding 1 (made deterministic in Fix 3). Catches superseded searches still running SQL. The shared database queue
    /// is held busy; four queries are typed one after another, and each is waited for until it has reached the point where it
    /// starts its search (the model's `reachedQueue` hook) before the next one cancels it. Only then is the queue released,
    /// and the test waits until all four searches have finished (run or skipped) before it counts the `MATCH` statements the
    /// database traced: exactly 1, for the last query. Every wait is bounded, and the queue is always released.
    func testSupersededQueriesNeverReachTheDatabase() async throws {
        let matches = CallLog(), events = CallLog()
        let database = try RecapDatabase(path: ":memory:", onStatement: { if $0.contains("MATCH") { matches.add($0) } })
        let f = try SearchFixture(database: database)
        try f.chunk("alpha beta gamma", f.t(0))
        let model = SearchModel(search: f.search, debounce: .zero)
        model.testHooks = SearchModel.TestHooks(reachedQueue: { events.add("reached:\($0)") }, finished: { events.add("finished:\($0)") })
        func wait(for event: String, seconds: Double = 10) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !events.values.contains(event) {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { try? database.queue.write { _ in held.signal(); _ = release.wait(timeout: .now() + 30) } }
        defer { release.signal() }   // always released, even when an assertion below fails
        XCTAssertEqual(held.wait(timeout: .now() + 5), .success, "the queue is held")
        let queries = ["al", "alp", "alph", "alpha"]
        for text in queries {
            model.setQuery(text)
            let reached = await wait(for: "reached:\(text)")
            XCTAssertTrue(reached, "\(text) reached its search")
        }
        XCTAssertTrue(events.values.contains("reached:alpha"))
        release.signal()
        for text in queries {
            let finished = await wait(for: "finished:\(text)")
            XCTAssertTrue(finished, "\(text) finished (ran or skipped)")
        }
        await model.settle()
        XCTAssertEqual(matches.values.count, 1, "only the latest query reached the database")
        XCTAssertEqual(model.outcome?.query, "alpha")
        XCTAssertEqual(model.outcome?.result.groups.count, 1)
    }

    /// Fix 2, finding 1. Catches the search running on the main actor (it must stay off it) and a cancelled search being
    /// started at all: a query cancelled before it begins never calls `run`.
    func testSearchRunsOffTheMainThreadAndNotWhenAlreadyCancelled() async throws {
        let log = CallLog()
        let model = try model(debounce: .milliseconds(200)) { text in log.add("\(text) main=\(Thread.isMainThread)"); return .empty }
        model.setQuery("gone")
        model.setQuery("kept")
        await model.settle()
        XCTAssertEqual(log.values, ["kept main=false"], "the cancelled query never ran, and the survivor ran off the main thread")
    }

    /// Catches the debounce not coalescing typing: three quick edits run one search for the last text.
    func testDebounceRunsOnlyTheLastQuery() async throws {
        let log = CallLog()
        let model = try model(debounce: .milliseconds(150)) { text in log.add(text); return .empty }
        model.setQuery("c"); model.setQuery("ce"); model.setQuery("ced")
        await model.settle()
        XCTAssertEqual(log.values, ["ced"])
    }

    /// Audit F2. Catches search by meaning repeating an exact match or landing on a newer query: it is told which lines
    /// the exact search shows, and its cards land under the query that asked for them.
    func testMeaningCardsComeAfterTheExactSearchAndSkipItsLines() async throws {
        final class Seen: @unchecked Sendable {
            private let lock = NSLock(); private var sets: [Set<String>] = []
            func add(_ set: Set<String>) { lock.lock(); sets.append(set); lock.unlock() }
            var last: Set<String>? { lock.lock(); defer { lock.unlock() }; return sets.last }
        }
        let f = try SearchFixture()
        try f.chunk("cedar boards", f.t(0)); try f.chunk("lumber for the deck", f.t(100)); try f.drain()
        let search = f.search, seen = Seen()
        let meaning = SearchMeaning { query, excluding in
            seen.add(excluding)
            // Stands in for the mirror: "cedar" means both lines, one of which the exact search already shows.
            guard query == "cedar", let hits = try? search.lines(matchingAny: ["cedar", "lumber"], within: .everything, limit: nil) else { return [] }
            return (try? search.groups(for: hits, excluding: excluding)) ?? []
        }
        let model = SearchModel(search: search, debounce: .zero, meaning: meaning, meaningPause: .zero)
        model.setQuery("cedar"); await model.settle()
        let exact = try XCTUnwrap(model.outcome?.result.groups.flatMap(\.hits))
        XCTAssertEqual(exact.map(\.anchor.quote), ["cedar boards"])
        XCTAssertEqual(seen.last, Set(exact.map(KeywordSearch.key)))
        XCTAssertEqual(model.meaning.flatMap(\.hits).map(\.anchor.quote), ["lumber for the deck"], "an exact match never repeats under By Meaning")
        model.setQuery("walnut"); await model.settle()
        XCTAssertTrue(model.meaning.isEmpty, "the old query's meaning cards leave with it")
    }

    /// Catches a failed search crashing or showing stale results.
    func testFailedSearchSetsFailureAndClearsResults() async throws {
        struct Boom: Error {}
        let model = try model { text in if text == "bad" { throw Boom() }; return .empty }
        model.setQuery("good"); await model.settle()
        XCTAssertNotNil(model.outcome)
        model.setQuery("bad"); await model.settle()
        XCTAssertTrue(model.failed); XCTAssertNil(model.outcome)
    }

    /// Catches the open callback: it returns false when no Home recap holds the line (the screen then stays open), and true
    /// when one does.
    func testOpenCallbackReturnsFalseWhenNoHomeRecapHoldsTheLine() throws {
        let model = try model()
        let hit = KeywordSearch.Hit(anchor: .init(segmentID: 4, start: 4_000_000, end: 4_005_000, quote: "x"), conversationID: nil, importUID: nil)
        let held = home("text-1", [line(1, segment: 4, start: 4_000)])
        var asked: [(Int64, Int64, String?)] = []
        let none = model.open(hit) { seg, start, uid in asked.append((seg, start, uid)); return SearchOpening.conversation(segmentID: seg, startMilliseconds: start, importUID: uid, in: []) != nil }
        XCTAssertFalse(none)
        XCTAssertEqual(asked.count, 1); XCTAssertEqual(asked[0].0, 4); XCTAssertEqual(asked[0].1, 4_000_000); XCTAssertNil(asked[0].2)
        XCTAssertTrue(model.open(hit) { seg, start, uid in SearchOpening.conversation(segmentID: seg, startMilliseconds: start, importUID: uid, in: [held]) != nil })
        let importHit = KeywordSearch.Hit(anchor: hit.anchor, conversationID: nil, importUID: "u")
        _ = model.open(importHit) { _, _, uid in XCTAssertEqual(uid, "u"); return false }
    }

    // MARK: sample mode

    func testShortMatchShowsTheStoredRecapsWholeMinutes() throws {
        let f = try SearchFixture()
        try f.chunk("carpool", f.t(0), f.t(120))
        try f.chunk("later words", f.t(120), f.t(360))
        try f.drain()
        let group = try XCTUnwrap(f.search.ownerSearch("carpool").groups.first)
        XCTAssertEqual(group.hits.count, 1)
        XCTAssertEqual(group.hits[0].anchor.end - group.hits[0].anchor.start, 120_000)
        XCTAssertEqual(Int(group.length / 60), 6)
        XCTAssertEqual(DayLine.length(duration: group.length), DayLine.length(minutes: 6))
    }

    func testShortSampleMatchShowsTheHomeRecapsWholeMinutes() throws {
        let sample = RecapSampleDay.conversations()
        let search = try SearchLaunch.makeSampleSearch(conversations: sample)
        for term in ["cedar", "carpool", "club"] {
            let groups = try search.ownerSearch(term).groups
            XCTAssertFalse(groups.isEmpty, term)
            for group in groups {
                let hit = try XCTUnwrap(group.hits.first)
                let home = try XCTUnwrap(SearchOpening.conversation(segmentID: hit.anchor.segmentID,
                    startMilliseconds: hit.anchor.start, importUID: nil, in: sample))
                XCTAssertEqual(DayLine.length(duration: group.length), DayLine.length(duration: home.length), term)
                XCTAssertEqual(group.start, home.startMilliseconds, term)
                XCTAssertEqual(group.end, home.endMilliseconds, term)
            }
        }
    }

    /// ROW (rendered path). Catches the sample search drifting from Home's sample cards: "cedar" gives two cards, the 9:40 AM one
    /// today and the 5:30 PM one yesterday, and each hit opens its Home recap (sample-4 and sample-5).
    func testSampleSearchFindsTheTwoCedarCardsAndOpensTheirHomeRecaps() throws {
        let sample = RecapSampleDay.conversations()
        let search = try SearchLaunch.makeSampleSearch(conversations: sample)
        let result = try search.ownerSearch("cedar")
        XCTAssertEqual(result.groups.count, 2)
        XCTAssertEqual(result.groups.map(\.kind), [.conversation, .conversation])
        let opened = result.groups.map { group in
            SearchOpening.conversation(segmentID: group.hits[0].anchor.segmentID, startMilliseconds: group.hits[0].anchor.start, importUID: nil, in: sample)?.id
        }
        XCTAssertEqual(opened, ["sample-4", "sample-5"])
        for group in result.groups { XCTAssertNotNil(group.conversationID); XCTAssertFalse(group.title.isEmpty) }
        let calendar = Calendar.current
        let first = Date(timeIntervalSince1970: Double(result.groups[0].start) / 1000)
        XCTAssertEqual(calendar.component(.hour, from: first), 9); XCTAssertEqual(calendar.component(.minute, from: first), 40)
        let second = Date(timeIntervalSince1970: Double(result.groups[1].start) / 1000)
        XCTAssertEqual(calendar.component(.hour, from: second), 17)
        XCTAssertEqual(SearchPresentation.countLine(groups: result.groups.count, query: "cedar"), "2 recaps mention \"cedar\"")
    }
}
