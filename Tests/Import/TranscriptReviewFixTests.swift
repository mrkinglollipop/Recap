import XCTest
@testable import Recap

/// Slice IM1, fix round 1: one test per review finding that is about parsing and timing rules (X2, X3, X4, X5,
/// C1, C5). The encoding and hygiene findings (C2, C3, C6) are in ImportTextDecodingTests and the hostile-input
/// findings (X1, C4) in TranscriptHostileInputTests. Every test names the failure it catches.
final class TranscriptReviewFixTests: XCTestCase {
    // MARK: Times (C1, C5)

    private func plain(_ starts: [Int64]) -> String {
        vtt(starts.enumerated().map { i, start in (start, start + 1000, i % 2 == 0 ? "A" : "B", "cue number \(i)") })
    }

    // Catches (C1, C5): two recordings joined, so the clock restarts at 00:00:00 half way. The backwards count
    // compared each cue only with the one before it and found one step in 100, so the file was accepted as timed
    // and the whole second half was raised to the last start of the first half and given zero length, all at one
    // instant. Counted against the running maximum, half the cues are behind and the import is untimed.
    func testClockRestartMakesTheImportUntimed() throws {
        let starts: [Int64] = (0..<50).map { Int64($0) * 10_000 } + (0..<50).map { Int64($0) * 10_000 }
        let t = try parseFile(plain(starts))
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertTrue(t.noTimesFound)
        XCTAssertNil(t.durationMs)
        // The decision is the Chunker's own, on units: 49 of 100 are behind the running maximum.
        let units = starts.map { ImportTextUnit(speaker: nil, text: "x", start: $0, end: $0 + 1000) }
        guard case .untimed = Chunker.decideTiming(units) else { return XCTFail("a restarted clock must be untimed") }
    }

    // Catches (C1): one cue mistyped far ahead (05:00:00 in a recording of minutes) pinning every later cue to 5 h
    // and being stored as timed. Every cue behind that outlier is behind the running maximum.
    func testOneFarAheadOutlierMakesTheImportUntimed() throws {
        var starts: [Int64] = (0..<100).map { Int64($0) * 10_000 }
        starts[10] = 18_000_000
        let t = try parseFile(plain(starts))
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertTrue(t.noTimesFound)
        // The same outlier on the very last cue holds nothing back, so it stays timed.
        var last = (0..<100).map { Int64($0) * 10_000 }
        last[99] = 18_000_000
        XCTAssertEqual(try parseFile(plain(last)).timing, .given)
    }

    // Catches (C5): a single cue out of order followed by resumed ascending times being treated as untimed (it is
    // one cue in twenty, under the 10% line), or its start being stored before the cue above it.
    func testOneIsolatedOutOfOrderCueStaysTimedAndIsRaised() throws {
        var starts: [Int64] = (0..<20).map { Int64($0) * 10_000 }
        starts[10] = 5_000
        let t = try parseFile(plain(starts))
        XCTAssertEqual(t.timing, .given)
        let offsets = t.chunks.map(\.startOffsetMs)
        XCTAssertEqual(offsets, offsets.sorted(), "stored starts never go backwards")
        XCTAssertEqual(offsets.count, 20)
        XCTAssertEqual(offsets[10], 90_000, "the early cue is raised to the latest start so far (cue 9), not to its own 5 s")
    }

    // MARK: Timed text prose (X2)

    // Catches (X2): ordinary prose whose lines end in a clock time ("We meet at 2:05") read as three speaker and
    // time headers with empty bodies, all discarded, and the import refused as "Nothing to import".
    func testProseLinesEndingInTimesAreKeptAsProse() throws {
        let text = "We meet at 2:05\nWe leave at 3:10\nWe return at 4:15"
        for t in [try parseFile(text), try parsePaste(text)] {
            XCTAssertEqual(t.timing, .estimated)
            XCTAssertFalse(t.noTimesFound)
            XCTAssertEqual(t.chunks.map(\.text).joined(separator: " "), "We meet at 2:05 We leave at 3:10 We return at 4:15")
            XCTAssertEqual(t.wordCount, 12)
        }
    }

    // Catches (X2): inside a real timed-text file, a header-only line with no body under it dropped with its words.
    func testHeaderOnlyLineInsideATimedTextFileIsKeptAsProse() throws {
        var blocks: [String] = []
        for i in 0..<10 {
            let seconds = i * 10
            blocks.append("\(i % 2 == 0 ? "Ana" : "Ben") \(seconds / 60):\(String(format: "%02d", seconds % 60))\nentry number \(i)")
        }
        blocks.append("We meet at 2:05")
        let t = try parseFile(blocks.joined(separator: "\n\n"))
        XCTAssertEqual(t.format, .timedText)
        XCTAssertEqual(t.timing, .given)
        XCTAssertTrue(t.chunks.contains { $0.text == "We meet at 2:05" && $0.speaker == nil }, "\(t.chunks.map(\.text))")
        XCTAssertEqual(t.wordCount, 10 * 3 + 4)
    }

    // MARK: SubRip (X3)

    private func srt(_ cues: [(timing: String, text: String)]) -> String {
        cues.enumerated().map { i, cue in "\(i + 1)\n\(cue.timing)\n\(cue.text)" }.joined(separator: "\n\n")
    }

    private func stamp(_ seconds: Int) -> String { String(format: "00:%02d:%02d,000", seconds / 60, seconds % 60) }

    private func goodCues(_ n: Int) -> [(timing: String, text: String)] {
        (0..<n).map { (timing: "\(stamp($0 * 10)) --> \(stamp($0 * 10 + 1))", text: "words of cue \($0)") }
    }

    // Catches (X3): a cue with an invalid time (minute 99) not being recognised as a cue, so its number, its timing
    // line and its words were appended to the cue above and read at that cue's time, with the import still "given".
    func testMalformedSubRipCueKeepsItsWordsAndLeavesTheCueAboveAlone() throws {
        var cues = goodCues(10)
        cues[4] = (timing: "00:99:03,000 --> 00:99:04,000", text: "orphan words")
        let t = try parseFile(srt(cues))
        XCTAssertEqual(t.format, .subrip)
        XCTAssertEqual(t.timing, .given, "9 of 10 cues are timed")
        let all = t.chunks.map(\.text).joined(separator: " ")
        XCTAssertFalse(all.contains("-->"), all)
        XCTAssertFalse(all.contains("00:99"), all)
        XCTAssertEqual(all, (0..<10).map { $0 == 4 ? "orphan words" : "words of cue \($0)" }.joined(separator: " "))
        XCTAssertEqual(t.wordCount, 9 * 4 + 2, "the malformed cue's number line is not a word")
    }

    // Catches (X3): two malformed cues in ten (80% timed, under the 90% line) still reported as timed with
    // noTimesFound false, because the malformed cues' words had been folded into the valid ones.
    func testTwoMalformedSubRipCuesInTenMakeTheImportUntimed() throws {
        var cues = goodCues(10)
        cues[3] = (timing: "00:99:03,000 --> 00:99:04,000", text: "orphan one")
        cues[6] = (timing: "00:00:70,000 --> 00:00:71,000", text: "orphan two")
        let t = try parseFile(srt(cues))
        XCTAssertEqual(t.format, .subrip)
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertTrue(t.noTimesFound)
        XCTAssertEqual(t.wordCount, 8 * 4 + 4)
    }

    // Catches (X3): a file whose first cue is malformed not being recognised as SubRip at all (read as plain text).
    func testSubRipWithAMalformedFirstCueIsStillSubRip() throws {
        var cues = goodCues(10)
        cues[0] = (timing: "00:99:03,000 --> 00:99:04,000", text: "first words")
        let t = try parseFile(srt(cues))
        XCTAssertEqual(t.format, .subrip)
        XCTAssertEqual(t.timing, .given)
        XCTAssertFalse(t.chunks.map(\.text).joined().contains("-->"))
        // A bare arrow in prose is not a cue.
        XCTAssertNotEqual(try parseFile("1\nit went 3 --> 4 and then stopped").format, .subrip)
    }

    // MARK: WebVTT cue length (X4)

    private func twoVoiceCue(_ each: Int) -> String {
        "WEBVTT\n\n00:00:00.000 --> 00:00:05.000\n<v Ana>\(String(repeating: "a", count: each))</v><v Ben>\(String(repeating: "b", count: each))</v>\n"
    }

    // Catches (X4): the 20,000 character cue limit checked per voice, so one cue holding two voices of 10,001
    // characters each (20,002 in all) was accepted. The limit is on the whole cue, labels excluded.
    func testCueLimitCountsAllVoicesInTheCue() throws {
        XCTAssertThrowsError(try parseFile(twoVoiceCue(10_001))) {
            XCTAssertEqual($0 as? ImportTextError, .cueTooLong(characters: 20_002, limit: 20_000))
        }
        let atLimit = try parseFile(twoVoiceCue(10_000))
        XCTAssertEqual(atLimit.speakers, ["Ana", "Ben"])
        XCTAssertEqual(atLimit.chunks.map(\.text.unicodeScalars.count), [10_000, 10_000])
    }

    // MARK: Markdown headings (X5)

    // Catches (X5): the final "#" of a heading's own text deleted ("# We use C#" stored as "We use C"). A closing
    // sequence of hashes counts only when whitespace comes before it (CommonMark).
    func testHeadingTextEndingInHashKeepsItAndClosingHashesGo() throws {
        let t = try parseFile("# We use C#\n\n## Closed ##\n\n### Both C# ###\n\n# F#\n\n# #\n\nbody", ext: "md")
        XCTAssertEqual(t.chunks.map(\.text), ["We use C#", "Closed", "Both C#", "F#", "body"])
    }

    // MARK: Review fix round 2

    // Catches (fix2, Codex, X3): cue boundaries decided by the timestamp's shape. A numbered cue whose timing line has
    // letters in a field ("00:xx:03,000 --> 00:xx:04,000") was not a cue, so its number, timing line and words were
    // appended to the cue above it, and the malformed cue left the timing denominator.
    func testNumberedSubRipCueWithLettersInItsTimestampIsAnUntimedUnit() throws {
        var cues = goodCues(10)
        cues[4] = (timing: "00:xx:03,000 --> 00:xx:04,000", text: "orphan words")
        let one = try parseFile(srt(cues))
        XCTAssertEqual(one.format, .subrip)
        XCTAssertEqual(one.timing, .given, "9 of 10 cues are timed")
        let all = one.chunks.map(\.text).joined(separator: " ")
        XCTAssertFalse(all.contains("-->") || all.contains("xx"), all)
        XCTAssertEqual(all, (0..<10).map { $0 == 4 ? "orphan words" : "words of cue \($0)" }.joined(separator: " "))

        cues[7] = (timing: "0O:00:03,000 --> 00:00:04,000", text: "orphan two") // letter O for zero
        let two = try parseFile(srt(cues))
        XCTAssertEqual(two.timing, .estimated, "2 malformed cues in 10 leave 80% timed")
        XCTAssertTrue(two.noTimesFound)
        XCTAssertEqual(two.wordCount, 8 * 4 + 4)
        XCTAssertFalse(two.chunks.map(\.text).joined(separator: " ").contains("-->"))

        // A malformed first cue still makes the file SubRip, and prose with an arrow in it still does not.
        var first = goodCues(10)
        first[0] = (timing: "00:xx:03,000 --> 00:xx:04,000", text: "first words")
        XCTAssertEqual(try parseFile(srt(first)).format, .subrip)
        XCTAssertNotEqual(try parseFile("1\nit went from a --> b and stopped").format, .subrip)
    }

    // Catches (fix2, Codex, X4): the cue limit counting a recognised "Name: " prefix. The prefix rule runs after the
    // cue is read, so the label was counted: "Ana: " plus exactly 20,000 body characters was refused as 20,005.
    func testCueLimitExcludesRecognisedSpeakerPrefixes() throws {
        func file(body: Int) -> String {
            vtt([(0, 1000, nil, "Ana: " + String(repeating: "x", count: body)),
                 (5000, 6000, nil, "Ana: second cue"), (9000, 10_000, nil, "Ana: third cue")])
        }
        let atLimit = try parseFile(file(body: 20_000))
        XCTAssertEqual(atLimit.speakers, ["Ana"])
        XCTAssertEqual(atLimit.chunks.first?.text.unicodeScalars.count, 20_000)
        XCTAssertThrowsError(try parseFile(file(body: 20_001))) {
            XCTAssertEqual($0 as? ImportTextError, .cueTooLong(characters: 20_001, limit: 20_000))
        }
    }
}
