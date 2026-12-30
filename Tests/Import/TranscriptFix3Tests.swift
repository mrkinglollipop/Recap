import XCTest
@testable import Recap

/// Slice IM1, fix round 3: the SubRip cue grammar and the encoding order. Every test names the failure it catches.
final class TranscriptFix3Tests: XCTestCase {
    private func cp1252(_ s: String) -> Data { s.data(using: .windowsCP1252)! }

    private func srt(_ cues: [(timing: String, text: String)]) -> String {
        cues.enumerated().map { i, cue in "\(i + 1)\n\(cue.timing)\n\(cue.text)" }.joined(separator: "\n\n")
    }

    private func goodCues(_ n: Int) -> [(timing: String, text: String)] {
        func stamp(_ s: Int) -> String { String(format: "00:%02d:%02d,000", s / 60, s % 60) }
        return (0..<n).map { (timing: "\(stamp($0 * 10)) --> \(stamp($0 * 10 + 1))", text: "words of cue \($0)") }
    }

    // MARK: Findings

    // Catches (fix3, Codex): a number line above a prose line holding "-->" taken as a SubRip cue, so the number and
    // the prose line ("2026 roadmap --> Q4 delivery") were dropped and only the last line was imported.
    func testNumberedProseWithAnArrowKeepsEveryWord() throws {
        let text = "1\n2026 roadmap --> Q4 delivery\nKeep this paragraph"
        for t in [try parseFile(text), try parsePaste(text)] {
            XCTAssertNotEqual(t.format, .subrip)
            XCTAssertFalse(t.noTimesFound)
            let all = t.chunks.map(\.text).joined(separator: " ")
            XCTAssertEqual(all, "1 2026 roadmap --> Q4 delivery Keep this paragraph")
        }
    }

    // Catches (fix3, Codex): a numbered cue whose timing line has a letter in the first field
    // ("OO:00:03,000 --> ...") not being a cue boundary, so it merged into the cue above with its timestamp debris,
    // left the timing denominator, and the import stayed "given" with 2 of 10 cues untimed.
    func testDamagedFirstFieldCuesAreTheirOwnUntimedUnits() throws {
        var cues = goodCues(10)
        cues[3] = (timing: "OO:00:03,000 --> 00:00:04,000", text: "orphan one")
        let one = try parseFile(srt(cues))
        XCTAssertEqual(one.format, .subrip)
        XCTAssertEqual(one.timing, .given, "9 of 10 cues are timed")
        XCTAssertEqual(one.chunks.map(\.text).joined(separator: " "),
                       (0..<10).map { $0 == 3 ? "orphan one" : "words of cue \($0)" }.joined(separator: " "))

        cues[6] = (timing: "OO:00:03,000 --> 00:00:04,000", text: "orphan two")
        let two = try parseFile(srt(cues))
        XCTAssertEqual(two.format, .subrip)
        XCTAssertEqual(two.timing, .estimated, "2 damaged cues in 10 leave 80% timed")
        XCTAssertTrue(two.noTimesFound)
        let all = two.chunks.map(\.text).joined(separator: " ")
        XCTAssertFalse(all.contains("-->") || all.contains("OO:"), all)
        XCTAssertEqual(all, (0..<10).map { $0 == 3 ? "orphan one" : $0 == 6 ? "orphan two" : "words of cue \($0)" }
            .joined(separator: " "))
        XCTAssertEqual(two.wordCount, 8 * 4 + 2 * 2)
    }

    // Catches (fix3, Codex): valid Windows-1252 refused because three accidental valid UTF-8 pairs ("É…" is C9 85)
    // outnumbered three to one the bad run of its curly apostrophe (92), so a count threshold called it damaged UTF-8.
    func testWindows1252WithRepeatedAccidentalPairsDecodes() throws {
        let sample = "CAF\u{C9}\u{2026} CAF\u{C9}\u{2026} CAF\u{C9}\u{2026} don\u{2019}t leave"
        let decoded = try TextDecoding.decodeReporting(cp1252(sample))
        XCTAssertEqual(decoded.text, sample)
        XCTAssertEqual(decoded.reading, .windows1252)
        let parsed = try TranscriptParser.parse(fileData: cp1252("Priya: " + sample), timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(parsed.chunks.map(\.text), [sample])
        XCTAssertEqual(parsed.speakers, ["Priya"])
    }

    // MARK: Fix round 4

    // Catches (fix4, Codex): valid Windows-1252 Portuguese refused because Ã (C3) was treated as a mojibake lead
    // outright, so "AMANHÃ…" (C3 85, Ã then an ellipsis) threw notReadableText. Ã now follows the same
    // closing-punctuation rule as every other letter; "Ã©" (C3 A9, UTF-8 é) is still a signature and still refused.
    func testWindows1252PortugueseCapitalTildeBeforeAnEllipsisDecodes() throws {
        let sample = "AMANH\u{C3}\u{2026} n\u{E3}o"
        let decoded = try TextDecoding.decodeReporting(cp1252(sample))
        XCTAssertEqual(decoded.text, sample)
        XCTAssertEqual(decoded.reading, .windows1252)
        let parsed = try TranscriptParser.parse(fileData: cp1252("Ana: " + sample + "\n\nRui: AT\u{C9} AMANH\u{C3}\u{2019}s ok"),
                                                timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(parsed.chunks.map(\.text), [sample, "AT\u{C9} AMANH\u{C3}\u{2019}s ok"])
        XCTAssertThrowsError(try TextDecoding.decode(Data(Array("caf".utf8) + [0xC3, 0xA9] + Array(" don".utf8) + [0x92, 0x74]))) {
            XCTAssertEqual($0 as? ImportTextError, .notReadableText, "UTF-8 é beside a Windows-1252 apostrophe")
        }
    }

    // Catches (fix4, Codex): an unnumbered, tightly packed SubRip cue whose last line is digits ("1234") losing
    // that line, because any digit line above a timing line was taken as the next cue's number. Only a number that
    // opens a block is an index; digits inside packed cue text are words.
    func testPackedSubRipKeepsADigitLineAboveTheNextTiming() throws {
        let packed = "00:00:00,000 --> 00:00:01,000\nThe PIN is\n1234\n00:00:03,000 --> 00:00:04,000\nKeep it safe."
        let t = try parseFile(packed)
        XCTAssertEqual(t.format, .subrip)
        XCTAssertEqual(t.timing, .given)
        XCTAssertEqual(t.chunks.map(\.text).joined(separator: " "), "The PIN is 1234 Keep it safe.")
        XCTAssertEqual(t.wordCount, 7)

        // Packed and numbered: a digit line not opening a block is ambiguous, so it is kept as words.
        let packedNumbered = "1\n00:00:00,000 --> 00:00:01,000\nhello\n2\n00:00:03,000 --> 00:00:04,000\nworld"
        XCTAssertEqual(try parseFile(packedNumbered).chunks.map(\.text).joined(separator: " "), "hello 2 world")

        // Numbers that open a block are still indexes, for clean and damaged timing lines alike.
        var cues = goodCues(10)
        cues[4] = (timing: "OO:00:41,000 --> 00:00:42,000", text: "orphan")
        XCTAssertEqual(try parseFile(srt(cues)).chunks.map(\.text).joined(separator: " "),
                       (0..<10).map { $0 == 4 ? "orphan" : "words of cue \($0)" }.joined(separator: " "))
    }

    // MARK: Cue grammar, table-driven

    // Catches: any line kind drifting between "timing line", "damaged timing line" and "not a timing line", across
    // every round's fixtures (fix1 minute 99 and second 70, fix2 "xx" and letter O, fix3 "OO" and the prose arrows).
    func testTimingLineGrammar() {
        let table: [(String, SubRipShape.TimingShape?)] = [
            ("00:00:01,000 --> 00:00:02,000", .clean),
            ("00:00:01.000 --> 00:00:02.000 X1:100 X2:200", .clean),
            ("1:02.5 --> 1:03.5", .clean),
            ("00:00:01,000-->00:00:02,000", .clean),
            ("00:99:03,000 --> 00:99:04,000", .clean),       // shape is clean; the clock range check fails later
            ("00:00:70,000 --> 00:00:71,000", .clean),
            ("00:xx:03,000 --> 00:xx:04,000", .damaged),
            ("0O:00:03,000 --> 00:00:04,000", .damaged),
            ("OO:00:03,000 --> 00:00:04,000", .damaged),     // letters in the first field
            ("00:00:03,000 --> 00:00:O4,000 align:start", .damaged),
            ("2026 roadmap --> Q4 delivery", nil),
            ("it went 3 --> 4 and then stopped", nil),
            ("it went from a --> b and stopped", nil),
            ("ab:cd --> ef:gh", nil),                        // no digit at all
            ("10 --> 20", nil),                              // no colon
            ("Note: 00:01 --> 00:02", nil),                  // words before the stamp
            ("00:00:01,000 -> 00:00:02,000", nil),           // no arrow
            ("00:00:01,000 --> ", nil),
            ("1234567890:00 --> 00:01", nil),                // a field longer than 9
        ]
        for (line, expected) in table {
            XCTAssertEqual(SubRipShape.timingShape(line), expected, line)
        }
    }

    // Catches: a damaged timing line starting a cue in the middle of a cue's text (where it is text), or failing to
    // start one where the grammar says it does (under a number that opens a block, or opening a block itself).
    func testCueBoundaryGrammar() {
        let damaged = "OO:00:03,000 --> 00:00:04,000"
        let clean = "00:00:03,000 --> 00:00:04,000"
        let table: [(lines: [String], index: Int, expected: Bool, why: String)] = [
            ([clean], 0, true, "clean, first line"),
            (["text", clean], 1, true, "clean, anywhere"),
            ([damaged], 0, true, "damaged, opens the file"),
            (["text", "", damaged], 2, true, "damaged, opens a block"),
            (["1", damaged], 1, true, "damaged, under a number that opens the file"),
            (["text", "", "7", damaged], 3, true, "damaged, under a number that opens a block"),
            (["text", damaged], 1, false, "damaged, inside a cue's text"),
            (["text", "7", damaged], 2, false, "damaged, under a number that does not open a block"),
            (["1", "2026 roadmap --> Q4 delivery"], 1, false, "prose under a number"),
        ]
        for row in table {
            XCTAssertEqual(SubRipShape.isBoundary(row.lines, at: row.index), row.expected, row.why)
        }
    }

    // Catches: whole files landing in the wrong shape or timing once the grammar is applied end to end.
    func testCueGrammarOverWholeFiles() throws {
        var unnumbered = goodCues(10).map { "\($0.timing)\n\($0.text)" }
        unnumbered[5] = "OO:00:51,000 --> 00:00:52,000\nwords of cue 5"
        let table: [(name: String, text: String, format: ImportTextFormat, timing: ImportTextTiming, words: String)] = [
            ("numbered prose", "1\n2026 roadmap --> Q4 delivery\nKeep this paragraph", .text, .estimated,
             "1 2026 roadmap --> Q4 delivery Keep this paragraph"),
            ("good SubRip", srt(goodCues(10)), .subrip, .given,
             (0..<10).map { "words of cue \($0)" }.joined(separator: " ")),
            ("unnumbered, one damaged cue opening a block", unnumbered.joined(separator: "\n\n"), .subrip, .given,
             (0..<10).map { "words of cue \($0)" }.joined(separator: " ")),
            ("fix4: packed cue ending in digits", "00:00:00,000 --> 00:00:01,000\nThe PIN is\n1234\n00:00:03,000 --> 00:00:04,000\nKeep it safe.",
             .subrip, .given, "The PIN is 1234 Keep it safe."),
            ("damaged first cue", "1\nOO:00:00,000 --> 00:00:01,000\nfirst\n\n2\n00:00:02,000 --> 00:00:03,000\nsecond",
             .subrip, .estimated, "first second"),
        ]
        for row in table {
            let t = try parseFile(row.text)
            XCTAssertEqual(t.format, row.format, row.name)
            XCTAssertEqual(t.timing, row.timing, row.name)
            XCTAssertEqual(t.chunks.map(\.text).joined(separator: " "), row.words, row.name)
        }
    }

    // MARK: Encoding order, table-driven

    // Catches: a reading chosen out of order (Windows-1252 before strict UTF-8, a guess after a BOM), damaged UTF-8
    // imported as "Ã©" garbage, or valid Windows-1252 refused, across every round's fixtures.
    func testEncodingOrder() {
        func utf16(_ s: String, bigEndian: Bool, bom: Bool) -> [UInt8] {
            var bytes: [UInt8] = bom ? (bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]) : []
            for unit in s.utf16 { bytes += bigEndian ? [UInt8(unit >> 8), UInt8(unit & 0xFF)] : [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
            return bytes
        }
        let accented = Array("Priya: Hello café, naïve résumé ok ".utf8)
        let emojiEnd = Array("Priya: Hello café, naïve résumé 😀".utf8)
        let table: [(name: String, bytes: [UInt8], expected: TextDecoding.Reading?)] = [
            ("UTF-8", Array("café ’ok’".utf8), .utf8),
            ("UTF-8 with BOM", [0xEF, 0xBB, 0xBF] + Array("café".utf8), .utf8BOM),
            ("UTF-16 LE with BOM", utf16("café", bigEndian: false, bom: true), .utf16LE),
            ("UTF-16 BE with BOM", utf16("café", bigEndian: true, bom: true), .utf16BE),
            ("UTF-32 LE with BOM", [0xFF, 0xFE, 0, 0, 0x41, 0, 0, 0], .utf32LE),
            // A Windows-1252 file whose only high bytes are C9 85 is also valid UTF-8 ("CAFɅ"): UTF-8 comes first.
            ("ambiguous: valid UTF-8 wins", [UInt8](cp1252("CAF\u{C9}\u{2026}")), .utf8),
            ("Windows-1252 letters", Array("caf".utf8) + [0xE9] + Array(" au lait, the na".utf8) + [0xEF] + Array("ve".utf8), .windows1252),
            ("Windows-1252 C1 punctuation", [UInt8](cp1252("He said it\u{2019}s \u{201C}fine\u{201D} \u{2014} \u{20AC}5")), .windows1252),
            ("fix2: one accidental pair", [UInt8](cp1252("CAF\u{C9}\u{2026} don\u{2019}t leave")), .windows1252),
            ("fix3: three accidental pairs", [UInt8](cp1252("CAF\u{C9}\u{2026} CAF\u{C9}\u{2026} CAF\u{C9}\u{2026} don\u{2019}t leave")), .windows1252),
            ("accidental pairs, no stray bytes elsewhere", [UInt8](cp1252("\u{DC}\u{2019}ber \u{C9}T\u{C9}\u{2019}s \u{201C}x")), .windows1252),
            ("accidental three-byte sequence (é…”)", [UInt8](cp1252("\u{201C}Il est all\u{E9}\u{2026}\u{201D}")), .windows1252),
            ("fix4: Portuguese AMANHÃ… não", [UInt8](cp1252("AMANH\u{C3}\u{2026} n\u{E3}o")), .windows1252),
            ("UTF-8 cut mid-character", Array(emojiEnd.dropLast(1)), nil),
            ("UTF-8 with a stray FF", accented + [0xFF] + Array(" more".utf8), nil),
            ("UTF-8 with an overlong C0 80", accented + [0xC0, 0x80] + Array(" more".utf8), nil),
            ("UTF-8 é beside a Windows-1252 apostrophe", Array("café don".utf8) + [0x92] + Array("t".utf8), nil),
            ("unassigned Windows-1252 bytes", [0x81, 0x8D, 0x8F, 0x90, 0x9D, 0x41], nil),
            ("Windows-1252 with an unassigned byte", Array("caf".utf8) + [0xE9, 0x81] + Array(" and more".utf8), nil),
            ("Shift-JIS with no BOM", [UInt8]("こんにちは、今日はいい天気ですね。".data(using: .shiftJIS)!), nil),
            ("UTF-16 LE with no BOM", utf16("hello there", bigEndian: false, bom: false), nil),
            ("UTF-8 with a NUL", Array("hello\u{0}world".utf8), nil),
            ("UTF-8 BOM, broken body", [0xEF, 0xBB, 0xBF, 0x41, 0xC3], nil),
            ("control-heavy binary", [0x01, 0x02, 0x03, 0x04, 0x41, 0x42, 0x43, 0x44], nil),
        ]
        for row in table {
            let result = try? TextDecoding.decodeReporting(Data(row.bytes))
            XCTAssertEqual(result?.reading, row.expected, row.name)
            if row.expected == nil {
                XCTAssertThrowsError(try TextDecoding.decode(Data(row.bytes)), row.name) {
                    XCTAssertEqual($0 as? ImportTextError, .notReadableText, row.name)
                }
            }
        }
    }

    // Catches: the mojibake signature drifting to "any valid pair" (refusing É…) or to nothing (accepting Ã©).
    func testMojibakeSignature() {
        let table: [(name: String, bytes: [UInt8], signature: Bool)] = [
            ("É… (C9 85)", [0x43, 0xC9, 0x85, 0x20], false),
            ("Ü’ (DC 92)", [0xDC, 0x92, 0x62], false),
            ("é…” (E9 85 94)", [0xE9, 0x85, 0x94], false),
            ("no sequence at all", [0x63, 0xE9, 0x20, 0x92], false),
            ("Ã© (é in UTF-8)", [0xC3, 0xA9], true),
            ("Ã… (fix4: Portuguese capital Ã before an ellipsis)", [0xC3, 0x85], false),
            ("Ã’ (fix4: Ã before a closing apostrophe)", [0xC3, 0x92], false),
            ("Â  (NBSP in UTF-8)", [0xC2, 0xA0], true),
            ("â€™ (’ in UTF-8)", [0xE2, 0x80, 0x99], true),
            ("ðŸ˜€ (emoji in UTF-8)", [0xF0, 0x9F, 0x98, 0x80], true),
            ("Ð¿ (Cyrillic п in UTF-8)", [0xD0, 0xBF], true),
            ("Å‚ (Polish ł in UTF-8)", [0xC5, 0x82], true),
        ]
        for row in table {
            XCTAssertEqual(TextDecoding.hasMojibakeSignature(row.bytes), row.signature, row.name)
        }
    }
}
