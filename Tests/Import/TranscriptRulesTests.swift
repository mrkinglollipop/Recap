import XCTest
@testable import Recap

/// Slice IM1, the rules: speakers (60%, 30 names, word and length bounds), timing (90% and 10%), the estimate,
/// front-matter dates, chunk bounds, the 80% timed-text rule, owner label. Every test names the failure it catches.
final class TranscriptRulesTests: XCTestCase {
    // MARK: Speakers

    /// `count` single-line paragraphs; the first `labelled` carry a "Name: " prefix.
    private func paragraphs(count: Int, labelled: Int, name: (Int) -> String = { $0 % 2 == 0 ? "Ana" : "Ben" }) -> String {
        (0..<count).map { i in i < labelled ? "\(name(i)): spoken words number \(i)" : "plain words number \(i)" }
            .joined(separator: "\n\n")
    }

    // Catches: the 60% rule off by one in either direction (6 of 10 and 60 of 100 accept; 5 of 10 and 59 of 100 do not),
    // and a rejected rule still stripping prefixes from the words.
    func testPrefixRuleSixtyPercentBothSidesOfTheLine() throws {
        for (count, labelled, accepted) in [(10, 6, true), (10, 5, false), (100, 60, true), (100, 59, false), (5, 3, true), (5, 2, false)] {
            let t = try parseFile(paragraphs(count: count, labelled: labelled))
            if accepted {
                XCTAssertEqual(t.speakers, ["Ana", "Ben"], "\(labelled)/\(count)")
                XCTAssertFalse(t.chunks.contains { $0.text.hasPrefix("Ana:") }, "\(labelled)/\(count)")
            } else {
                XCTAssertEqual(t.speakers, [], "\(labelled)/\(count)")
                XCTAssertTrue(t.chunks.contains { $0.text.hasPrefix("Ana: spoken") }, "rejected rule keeps the words as written")
            }
        }
    }

    // Catches: no limit of 30 distinct names (a list of "Note: ..." style headings would become 100 people), or
    // the limit applied off by one.
    func testPrefixRuleThirtyDistinctNames() throws {
        func text(names: Int) -> String { (0..<names).map { "Person\($0): hello number \($0)" }.joined(separator: "\n\n") }
        XCTAssertEqual(try parseFile(text(names: 30)).speakers.count, 30)
        XCTAssertEqual(try parseFile(text(names: 31)).speakers, [])
    }

    // Catches: names of more than 5 words or 40 characters accepted as speakers (sentences with a colon in them).
    func testLabelWordAndLengthBounds() {
        XCTAssertEqual(SpeakerLabels.validName("One Two Three Four Five"), "One Two Three Four Five")
        XCTAssertNil(SpeakerLabels.validName("One Two Three Four Five Six"))
        XCTAssertNotNil(SpeakerLabels.validName(String(repeating: "a", count: 40)))
        XCTAssertNil(SpeakerLabels.validName(String(repeating: "a", count: 41)))
        XCTAssertNil(SpeakerLabels.validName("   "))
        XCTAssertNil(SpeakerLabels.validName("12:30"), "a clock time is not a name")
        XCTAssertNil(SpeakerLabels.validName("Wait."), "sentence punctuation at the end is not a name")
        XCTAssertEqual(SpeakerLabels.splitLabel("Note: see 2:30 tomorrow")?.name, "Note")
        XCTAssertNil(SpeakerLabels.splitLabel("https://example.com is fine"), "a URL colon is not a label")
        XCTAssertNil(SpeakerLabels.splitLabel("Ratio 3:2 is common"), "a colon with no space after it is not a label")
        let t = try? parseFile((0..<6).map { "One Two Three Four Five Six: line \($0)" }.joined(separator: "\n\n"))
        XCTAssertEqual(t?.speakers, [], "six-word names are text")
    }

    // Catches: a <v Name> span subject to the 60% rule: it is always a label, even when it is the only cue.
    func testVoiceSpanIsAlwaysALabel() throws {
        let t = try parseFile(vtt([(0, 1000, "Solo", "one cue only")]))
        XCTAssertEqual(t.speakers, ["Solo"])
        let mixed = try parseFile(vtt([(0, 1000, "Solo", "tagged"), (5000, 6000, nil, "untagged one"), (9000, 10000, nil, "untagged two")]))
        XCTAssertEqual(mixed.speakers, ["Solo"])
    }

    // Catches: "Which one is you?" matching the wrong label or guessing between two.
    func testOwnerPreselectionAndRenaming() throws {
        XCTAssertEqual(SpeakerLabels.preselectedOwner(among: ["Priya", "Tomas"], displayName: "priya"), "Priya")
        XCTAssertEqual(SpeakerLabels.preselectedOwner(among: ["Priya", "Tomás"], displayName: " TOMAS "), "Tomás")
        XCTAssertNil(SpeakerLabels.preselectedOwner(among: ["Priya", "Tomas"], displayName: "Dan"))
        XCTAssertNil(SpeakerLabels.preselectedOwner(among: ["Sam", "sam"], displayName: "Sam"), "two matches is no match")
        XCTAssertNil(SpeakerLabels.preselectedOwner(among: ["Priya"], displayName: nil))
        let t = try parseFile(ImportTextFixtures.string("im1-plain-labelled.txt"))
        let me = t.renamingSpeaker("Priya")
        XCTAssertEqual(me.speakers, ["Me", "Tomas"])
        XCTAssertEqual(me.chunks.map(\.storedText), ["Me: Shall we start with the budget?", "Tomas: Sure. I have the numbers here.", "Me: Great."])
        XCTAssertEqual(t.renamingSpeaker("Nobody"), t, "'None of these' changes nothing")
    }

    // MARK: Timing

    private func cues(starts: [Int64?]) -> String {
        vtt(starts.enumerated().map { i, start in
            (start, (start ?? 0) + 1000, i % 2 == 0 ? "A" : "B", "cue number \(i)")
        })
    }

    // Catches: the 90% rule off by one (9 of 10 timed is timed, 8 of 10 is not; 8 of 9 is not), and untimed
    // stragglers inside a timed import landing at time zero.
    func testNinetyPercentTimedBothSidesOfTheLine() throws {
        var starts: [Int64?] = (0..<10).map { Int64($0) * 10_000 }
        starts[4] = nil
        let timed = try parseFile(cues(starts: starts))
        XCTAssertEqual(timed.timing, .given)
        XCTAssertFalse(timed.noTimesFound)
        let straggler = try XCTUnwrap(timed.chunks.first { $0.text == "cue number 4" })
        XCTAssertEqual(straggler.startOffsetMs, 31_000, "an untimed cue sits where the previous one ended")
        XCTAssertEqual(straggler.endOffsetMs, 31_000)

        starts[7] = nil
        let tooFew = try parseFile(cues(starts: starts))
        XCTAssertEqual(tooFew.timing, .estimated)
        XCTAssertTrue(tooFew.noTimesFound)
        XCTAssertEqual(tooFew.chunks.first?.startOffsetMs, 0)

        var nine: [Int64?] = (0..<9).map { Int64($0) * 10_000 }
        nine[3] = nil
        XCTAssertEqual(try parseFile(cues(starts: nine)).timing, .estimated, "8 of 9 is under 90%")
    }

    // Catches: the 10% backwards rule off by one (2 of 20 is timed, 3 of 20 is not) and a backwards time stored as a
    // chunk that starts before the one before it. This fixture is a descending run, so it cannot tell the previous
    // neighbour from the running maximum; TranscriptReviewFixTests.testClockRestart... and ...Outlier... do.
    func testBackwardsTimesTenPercentBothSidesOfTheLine() throws {
        func starts(backwards: Int) -> [Int64?] {
            var s: [Int64?] = (0..<(20 - backwards)).map { Int64($0) * 10_000 }
            for k in 0..<backwards { s.append(Int64(5_000 - k * 1_000)) } // each one earlier than the last
            return s
        }
        let two = try parseFile(cues(starts: starts(backwards: 2)))
        XCTAssertEqual(two.timing, .given)
        let offsets = two.chunks.map(\.startOffsetMs)
        XCTAssertEqual(offsets, offsets.sorted(), "stored starts never go backwards")
        XCTAssertEqual(two.chunks.last?.startOffsetMs, 170_000)
        let three = try parseFile(cues(starts: starts(backwards: 3)))
        XCTAssertEqual(three.timing, .estimated)
        XCTAssertTrue(three.noTimesFound)
        // Equal times are not backwards.
        let equal = try parseFile(cues(starts: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertEqual(equal.timing, .given)
    }

    // Catches: estimates not following word count ÷ 2.5 per second with a 2 s floor (1 word 2 s, 10 words 4 s,
    // 25 words 10 s), chunks not laid end to end, and the last untimed chunk not ending at the confirmed time.
    func testEstimateArithmeticAndPlacement() throws {
        func words(_ n: Int) -> String { (0..<n).map { _ in "word" }.joined(separator: " ") }
        let t = try parseFile([words(1), words(10), words(25)].joined(separator: "\n\n"))
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertEqual(t.chunks.map(\.startOffsetMs), [0, 2_000, 6_000])
        XCTAssertEqual(t.chunks.map(\.endOffsetMs), [2_000, 6_000, 16_000])
        XCTAssertEqual(t.spanMs, 16_000)
        let confirmedEnd: Int64 = 1_794_405_720_000
        let placed = t.place(at: confirmedEnd)
        XCTAssertEqual(placed.last?.endMs, confirmedEnd, "the last untimed chunk ends at the confirmed time")
        XCTAssertEqual(placed.first?.startMs, confirmedEnd - 16_000)
        for (a, b) in zip(placed, placed.dropFirst()) { XCTAssertEqual(a.endMs, b.startMs) }
    }

    // Catches: timed text placed by its end instead of its start.
    func testTimedTextPlacesFromTheConfirmedStart() throws {
        let t = try parseFile(ImportTextFixtures.string("im1-webvtt-zoom.vtt"))
        let confirmedStart: Int64 = 1_794_405_720_000
        let placed = t.place(at: confirmedStart)
        XCTAssertEqual(placed.map(\.startMs), [confirmedStart + 5_120, confirmedStart + 12_000])
        XCTAssertEqual(placed.map(\.endMs), [confirmedStart + 10_000, confirmedStart + 15_500])
    }

    // Catches: clock times written in the body being parsed as times (the doc says they are not).
    func testBodyClockTimesAreNotParsed() throws {
        let t = try parseFile("We met at 2:05 PM and left at 3:30.\n\nThe call ran 10:15 to 11:00 in total.")
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertFalse(t.noTimesFound)
        XCTAssertEqual(t.chunks.count, 2)
        XCTAssertTrue(t.chunks[0].text.contains("2:05 PM"))
    }

    // MARK: Timed text, the 80% rule

    private func headerEntries(preamble: Int, entries: Int) -> String {
        var blocks = (0..<preamble).map { "Intro paragraph number \($0)." }
        for i in 0..<entries {
            let seconds = (i + 1) * 5
            blocks.append("\(i % 2 == 0 ? "Ana" : "Ben") \(seconds / 60):\(String(format: "%02d", seconds % 60))\nbody text \(i)")
        }
        return blocks.joined(separator: "\n\n")
    }

    // Catches: the 80% coverage rule and the 3-header minimum off by one; and a shape that is recognized but still
    // untimed (8 of 10 entries timed is under the 90% timing rule).
    func testTimedTextEightyPercentBothSidesOfTheLine() throws {
        let edge = try parseFile(headerEntries(preamble: 2, entries: 8)) // 8 of 10 pieces: shape holds
        XCTAssertEqual(edge.format, .timedText)
        XCTAssertEqual(edge.timing, .estimated, "8 of 10 timed is under the 90% rule")
        XCTAssertTrue(edge.noTimesFound)
        XCTAssertEqual(try parseFile(headerEntries(preamble: 3, entries: 8)).format, .text, "8 of 11 is under 80%")
        let ninety = try parseFile(headerEntries(preamble: 1, entries: 9))
        XCTAssertEqual(ninety.format, .timedText)
        XCTAssertEqual(ninety.timing, .given)
        XCTAssertEqual(try parseFile(headerEntries(preamble: 0, entries: 2)).format, .text, "two headers are under the minimum of three")
        XCTAssertEqual(try parseFile(headerEntries(preamble: 0, entries: 3)).format, .timedText)
        XCTAssertEqual(try parseFile("[0:01] one\n[0:02] two").format, .text, "two bracket lines are under the minimum")
    }

    // Catches: header variants (parentheses, brackets, dashes, hours) not recognised, and a header with a colon in
    // the name or more than five words taken as a speaker line.
    func testTimedTextHeaderVariants() throws {
        let blocks = ["Priya (0:05)\nfirst", "Tomas [0:09]\nsecond", "Ana 0:20\ne1", "Ben 0:30\ne2", "Ana 0:40\ne3", "Ben 0:50\ne4",
                      "Ana 1:00\ne5", "Ben 1:10\ne6", "Priya - 1:02:03\nthird",
                      "I went to the market and bought some bread 4:15\nfourth"]
        let t = try parseFile(blocks.joined(separator: "\n\n"))
        XCTAssertEqual(t.format, .timedText)
        XCTAssertEqual(t.timing, .given)
        XCTAssertEqual(t.chunks.first?.speaker, "Priya")
        XCTAssertEqual(t.chunks.first?.startOffsetMs, 5_000)
        XCTAssertEqual(t.chunks.first(where: { $0.text == "second" })?.startOffsetMs, 9_000)
        XCTAssertEqual(t.chunks.first(where: { $0.text == "third" })?.startOffsetMs, 3_723_000)
        XCTAssertEqual(t.chunks.last?.speaker, nil)
        XCTAssertTrue(t.chunks.last?.text.hasSuffix("4:15 fourth") ?? false, "a long sentence ending in a time is not a header")
    }

    // MARK: Chunk bounds

    private func sameSpeakerCues(_ pairs: [(Int64, Int64, String)], speaker: String? = "A") throws -> [ParsedChunk] {
        try parseFile(vtt(pairs.map { ($0.0, $0.1, speaker, $0.2) })).chunks
    }

    // Catches: the 2 s merge gap off by one (1,999 ms merges, 2,000 ms does not).
    func testMergeGapBounds() throws {
        XCTAssertEqual(try sameSpeakerCues([(0, 1000, "one"), (2999, 4000, "two")]).count, 1)
        XCTAssertEqual(try sameSpeakerCues([(0, 1000, "one"), (3000, 4000, "two")]).count, 2)
        XCTAssertEqual(try sameSpeakerCues([(0, 1000, "one"), (500, 1500, "two")]).count, 1, "overlapping cues merge")
    }

    // Catches: the 60 s chunk cap off by one (exactly 60,000 ms merges, 60,001 ms does not).
    func testSixtySecondBound() throws {
        XCTAssertEqual(try sameSpeakerCues([(0, 30_000, "one"), (30_000, 60_000, "two")]).count, 1)
        XCTAssertEqual(try sameSpeakerCues([(0, 30_000, "one"), (30_000, 60_001, "two")]).count, 2)
    }

    // Catches: the 800 character cap off by one (400 + space + 399 = 800 merges; one more does not).
    func testEightHundredCharacterBound() throws {
        let a = String(repeating: "a", count: 400)
        let chunks800 = try sameSpeakerCues([(0, 1000, a), (1000, 2000, String(repeating: "b", count: 399))])
        XCTAssertEqual(chunks800.count, 1)
        XCTAssertEqual(chunks800[0].text.unicodeScalars.count, 800)
        XCTAssertEqual(try sameSpeakerCues([(0, 1000, a), (1000, 2000, String(repeating: "b", count: 400))]).count, 2)
        // A single cue over the cap stays whole: it is never cut.
        let whole = try sameSpeakerCues([(0, 1000, String(repeating: "c", count: 1_500))])
        XCTAssertEqual(whole.map(\.text.unicodeScalars.count), [1_500])
    }

    // Catches: a speaker change merged into the previous chunk, or two unlabelled cues failing to merge.
    func testSpeakerChangeAlwaysStartsANewChunk() throws {
        let t = try parseFile(vtt([(0, 1000, "A", "one"), (1000, 2000, "B", "two"), (2000, 3000, "A", "three"), (3000, 4000, nil, "four"), (4000, 5000, nil, "five")]))
        XCTAssertEqual(shape(t.chunks), ["0-1000 A | one", "1000-2000 B | two", "2000-3000 A | three", "3000-5000 - | four five"])
    }

    // MARK: Untimed paragraph cuts

    private func sentence(words n: Int, endsAt: Set<Int>) -> String {
        (1...n).map { endsAt.contains($0) ? "w\($0)." : "w\($0)" }.joined(separator: " ")
    }

    // Catches: a paragraph of 150 words cut, or one over 150 cut anywhere but the first sentence end at or after
    // word 150; and a paragraph with no sentence end after word 150 being cut mid-sentence.
    func testUntimedParagraphCutRule() {
        func counts(_ text: String) -> [Int] { Chunker.cutParagraph(text).map(Chunker.wordCount) }
        XCTAssertEqual(counts(sentence(words: 150, endsAt: [])), [150])
        XCTAssertEqual(counts(sentence(words: 150, endsAt: [150])), [150])
        XCTAssertEqual(counts(sentence(words: 151, endsAt: [150])), [150, 1])
        XCTAssertEqual(counts(sentence(words: 151, endsAt: [])), [151], "no sentence end: not cut mid-sentence")
        XCTAssertEqual(counts(sentence(words: 160, endsAt: [100, 155])), [155, 5])
        XCTAssertEqual(counts(sentence(words: 160, endsAt: [149, 150])), [150, 10])
        XCTAssertEqual(counts(sentence(words: 160, endsAt: [100, 160])), [160], "the only end after 150 is the last word")
        XCTAssertEqual(counts(sentence(words: 400, endsAt: [100, 200, 300, 400])), [200, 200])
        XCTAssertEqual(Chunker.cutParagraph(""), [])
    }

    // Catches: the same cut rule not reaching parsed paragraphs, and estimates not following the cut pieces.
    func testCutParagraphsAreEstimatedPerPiece() throws {
        let t = try parseFile(sentence(words: 160, endsAt: [155]))
        XCTAssertEqual(t.chunks.map { Chunker.wordCount($0.text) }, [155, 5])
        XCTAssertEqual(t.chunks.map(\.endOffsetMs), [62_000, 64_000])
    }

    // MARK: Even division for the long-import split (flow 2 amendment)

    private func chunks(_ speakers: [String?]) -> [ParsedChunk] {
        speakers.enumerated().map { ParsedChunk(speaker: $1, text: "xxxxxxxx", startOffsetMs: Int64($0) * 1000, endOffsetMs: Int64($0 + 1) * 1000) }
    }

    // Catches: a cut inside a speaker's turn when a turn boundary exists, a cut far from the even division when two
    // turn boundaries compete, and no cut where the speakers never change.
    func testEvenSplitPrefersSpeakerTurnsNearestTheDivision() {
        XCTAssertEqual(Chunker.evenSplitPoints(chunks(["A", "A", "A", "B", "B", "B"]), parts: 2), [3])
        XCTAssertEqual(Chunker.evenSplitPoints(chunks(["A", "A", "A", "A", "A", "B"]), parts: 2), [5], "the only turn wins over a closer chunk edge")
        XCTAssertEqual(Chunker.evenSplitPoints(chunks(["A", "B", "B", "B", "B", "B", "B", "A"]), parts: 2), [1], "equally near: the earlier turn")
        XCTAssertEqual(Chunker.evenSplitPoints(chunks([nil, nil, nil, nil]), parts: 2), [2], "no turns: the nearest chunk edge")
        XCTAssertEqual(Chunker.evenSplitPoints(chunks([nil, nil, nil, nil, nil, nil]), parts: 3), [2, 4])
        XCTAssertEqual(Chunker.evenSplitPoints(chunks(["A", "B"]), parts: 5), [1], "never more cuts than boundaries")
        XCTAssertEqual(Chunker.evenSplitPoints(chunks(["A"]), parts: 2), [])
    }

    // MARK: Front matter

    private func frontMatter(_ dateLine: String, tz: TimeZone = ImportTextFixtures.utc) throws -> ParsedTranscript {
        try parseFile("---\ntitle: Test\n\(dateLine)\n---\n\nBody text here.", tz: tz)
    }

    // Catches: ISO dates with and without an offset read in the wrong zone: an offset must win over the phone's
    // zone; no offset means the phone's zone (daylight time included); date-only prefills the day and leaves the time.
    func testFrontMatterDates() throws {
        let ny = ImportTextFixtures.newYork, utc = ImportTextFixtures.utc
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let withOffset = FrontMatterDate.instant(ms: 1_793_733_000_000, hadOffset: true)
        for line in ["date: 2026-11-03T14:10:00-05:00", "date: 2026-11-03T19:10:00Z", "date: 2026-11-03 19:10:00+00:00",
                     "date: \"2026-11-03T14:10:00-05:00\"", "date: 2026-11-03T14:10-0500", "date: 2026-11-03T14:10:00-05",
                     "date: 2026-11-03T14:10:00-05:00 # recorded"] {
            for tz in [ny, utc, tokyo] { XCTAssertEqual(try frontMatter(line, tz: tz).frontMatterDate, withOffset, "\(line) in \(tz.identifier)") }
        }
        XCTAssertEqual(try frontMatter("date: 2026-11-03T14:10:00+0200").frontMatterDate, .instant(ms: 1_793_707_800_000, hadOffset: true))
        XCTAssertEqual(try frontMatter("date: 2026-11-03T14:10:30.250Z").frontMatterDate, .instant(ms: 1_793_715_030_250, hadOffset: true))
        // No offset: read in the phone's zone.
        XCTAssertEqual(try frontMatter("date: 2026-11-03T14:10:00", tz: ny).frontMatterDate, .instant(ms: 1_793_733_000_000, hadOffset: false))
        XCTAssertEqual(try frontMatter("date: 2026-11-03T14:10:00", tz: utc).frontMatterDate, .instant(ms: 1_793_715_000_000, hadOffset: false))
        XCTAssertEqual(try frontMatter("date: 2026-11-03 14:10", tz: utc).frontMatterDate, .instant(ms: 1_793_715_000_000, hadOffset: false))
        XCTAssertEqual(try frontMatter("date: 2026-07-04T09:00:00", tz: ny).frontMatterDate, .instant(ms: 1_783_170_000_000, hadOffset: false),
                       "daylight time: 09:00 EDT is 13:00 UTC")
        // Date only: the day, no time.
        XCTAssertEqual(try frontMatter("date: 2026-11-03").frontMatterDate, .day(year: 2026, month: 11, day: 3))
        XCTAssertEqual(try frontMatter("date: '2026-11-03'", tz: tokyo).frontMatterDate, .day(year: 2026, month: 11, day: 3))
        XCTAssertEqual(try frontMatter("Date: 2028-02-29").frontMatterDate, .day(year: 2028, month: 2, day: 29))
    }

    // Catches: junk dates accepted (month 13, Feb 29 in a non-leap year, hour 25, words, trailing text), a bad date
    // making the whole front matter show up as text, and a missing date key mattering.
    func testFrontMatterBadDatesAreIgnoredButStillSkipped() throws {
        for line in ["date: 2026-13-01", "date: 2026-02-29", "date: 2026-11-03T25:00:00Z", "date: yesterday",
                     "date: 2026-11-03T14:10:00 extra", "date: 2026-11-31", "date: 2026-11-03T14:10:00+25:00", "date:", "title2: no date here"] {
            let t = try frontMatter(line)
            XCTAssertNil(t.frontMatterDate, line)
            XCTAssertEqual(t.format, .markdown, line)
            XCTAssertEqual(t.chunks.map(\.text), ["Body text here."], "front matter is never imported as words: \(line)")
        }
    }

    // Catches: a horizontal rule or an unclosed "---" at the top swallowing the document as "front matter".
    func testNotFrontMatter() throws {
        let unclosed = try parseFile("---\ndate: 2026-11-03\nHello world, this is the text.")
        XCTAssertNil(unclosed.frontMatterDate)
        XCTAssertTrue(unclosed.chunks.map(\.text).joined(separator: " ").contains("Hello world"))
        let rule = try parseFile("---\n\nSome prose here.\n\n---\n\nMore prose below.")
        XCTAssertNil(rule.frontMatterDate)
        XCTAssertEqual(rule.format, .text)
        XCTAssertTrue(rule.chunks.map(\.text).joined(separator: " ").contains("Some prose here."))
    }

    // Catches: Markdown handling applied to a plain file (a "#" in a transcript turned into a heading) or missing
    // from a .md file with no front matter.
    func testMarkdownCleaningOnlyForMarkdown() throws {
        let source = "# Heading one\n\n**Ana:** see [the plan](https://example.com/p) and ![chart](https://example.com/c.png) here.\n**Ben:** ok\n**Ana:** fine\n\n---\n\n> quoted line"
        let md = try parseFile(source, ext: "md")
        XCTAssertEqual(md.format, .markdown)
        XCTAssertEqual(md.chunks.map(\.text), ["Heading one", "see the plan and chart here.", "ok", "fine", "quoted line"])
        XCTAssertEqual(md.chunks.map(\.speaker), [nil, "Ana", "Ben", "Ana", nil])
        let plain = try parseFile("# Not a heading\n\nsecond paragraph")
        XCTAssertEqual(plain.format, .text)
        XCTAssertEqual(plain.chunks.map(\.text), ["# Not a heading", "second paragraph"])
    }
}
