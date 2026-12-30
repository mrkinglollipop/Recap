import XCTest
@testable import Recap

/// Slice IM1, limits: 5 MB a file, 1,000,000 pasted characters, 200,000 words after parsing, 20,000 characters in
/// any one cue. An import over a limit is refused with the number named and is never truncated.
/// Every test names the failure it catches.
final class TranscriptLimitsTests: XCTestCase {
    private func padded(_ head: String, toBytes total: Int) -> Data {
        var data = Data(head.utf8)
        data.append(Data(repeating: 0x20, count: total - data.count))
        return data
    }

    // Catches: the file limit off by one (5,000,000 bytes is accepted, 5,000,001 is refused with that number), and
    // the limit being applied after decoding instead of before any work.
    func testFileByteLimitBothSidesOfTheLine() throws {
        let atLimit = padded("hello world\n", toBytes: ImportTextLimits.fileBytes)
        XCTAssertEqual(try TranscriptParser.parse(fileData: atLimit).chunks.map(\.text), ["hello world"])
        let over = padded("hello world\n", toBytes: ImportTextLimits.fileBytes + 1)
        XCTAssertThrowsError(try TranscriptParser.parse(fileData: over)) {
            XCTAssertEqual($0 as? ImportTextError, .fileTooLarge(bytes: 5_000_001, limit: 5_000_000))
        }
        // Binary data of that size is refused for its size, before any decoding is attempted.
        var rng = SplitMix64(seed: 7)
        let noise = Data((0..<(ImportTextLimits.fileBytes + 10)).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
        XCTAssertThrowsError(try TranscriptParser.parse(fileData: noise)) {
            XCTAssertEqual($0 as? ImportTextError, .fileTooLarge(bytes: 5_000_010, limit: 5_000_000))
        }
    }

    // Catches: the paste limit off by one, or counted in bytes (a 1,000,000 character paste of accented letters is
    // 2 MB of UTF-8 and is accepted).
    func testPasteCharacterLimitBothSidesOfTheLine() throws {
        let head = "héllo wörld"
        let atLimit = head + String(repeating: " ", count: ImportTextLimits.pastedCharacters - head.unicodeScalars.count)
        XCTAssertEqual(atLimit.unicodeScalars.count, 1_000_000)
        XCTAssertEqual(try parsePaste(atLimit).chunks.map(\.text), ["héllo wörld"])
        XCTAssertThrowsError(try parsePaste(atLimit + " ")) {
            XCTAssertEqual($0 as? ImportTextError, .pasteTooLong(characters: 1_000_001, limit: 1_000_000))
        }
    }

    private func paragraphs(totalWords: Int, perParagraph: Int = 100) -> String {
        var out: [String] = []
        var remaining = totalWords
        var n = 0
        while remaining > 0 {
            let count = min(perParagraph, remaining)
            out.append((0..<count).map { _ in "w\(n % 10)" }.joined(separator: " "))
            remaining -= count; n += 1
        }
        return out.joined(separator: "\n\n")
    }

    // Catches: the 200,000 word limit off by one, a limit that truncates instead of refusing, and words lost
    // between parsing and chunking.
    func testWordLimitBothSidesOfTheLineAndNothingLost() throws {
        let atLimit = try parseFile(paragraphs(totalWords: 200_000))
        XCTAssertEqual(atLimit.wordCount, 200_000)
        XCTAssertEqual(atLimit.chunks.reduce(0) { $0 + Chunker.wordCount($1.text) }, 200_000, "nothing truncated")
        XCTAssertThrowsError(try parseFile(paragraphs(totalWords: 200_001))) {
            XCTAssertEqual($0 as? ImportTextError, .tooManyWords(words: 200_001, limit: 200_000))
        }
    }

    // Catches: the 20,000 character cue limit off by one, in a paragraph and in a WebVTT cue.
    func testCueCharacterLimitBothSidesOfTheLine() throws {
        let ok = String(repeating: "x", count: 20_000)
        let over = String(repeating: "x", count: 20_001)
        XCTAssertEqual(try parseFile(ok).chunks.first?.text.unicodeScalars.count, 20_000)
        XCTAssertThrowsError(try parseFile(over)) {
            XCTAssertEqual($0 as? ImportTextError, .cueTooLong(characters: 20_001, limit: 20_000))
        }
        XCTAssertEqual(try parseFile(vtt([(0, 1000, "A", ok)])).chunks.count, 1)
        XCTAssertThrowsError(try parseFile(vtt([(0, 1000, "A", over)]))) {
            XCTAssertEqual($0 as? ImportTextError, .cueTooLong(characters: 20_001, limit: 20_000))
        }
        // The limit is per cue, not per file: many cues of 19,000 characters are fine.
        var manyCues: [(start: Int64?, end: Int64, speaker: String?, text: String)] = []
        for i in 0..<5 { manyCues.append((Int64(i) * 10_000, Int64(i) * 10_000 + 1000, "A", String(repeating: "y", count: 19_000))) }
        XCTAssertEqual(try parseFile(vtt(manyCues)).chunks.count, 5)
    }

    // Catches: refusals with no number in them (the screen must say how far over the file was).
    func testRefusalMessagesNameTheNumber() {
        XCTAssertTrue(ImportTextError.fileTooLarge(bytes: 5_000_001, limit: 5_000_000).message.contains("5,000,001"))
        XCTAssertTrue(ImportTextError.fileTooLarge(bytes: 5_000_001, limit: 5_000_000).message.contains("5,000,000"))
        XCTAssertTrue(ImportTextError.pasteTooLong(characters: 1_000_001, limit: 1_000_000).message.contains("1,000,001"))
        XCTAssertTrue(ImportTextError.tooManyWords(words: 200_001, limit: 200_000).message.contains("200,001"))
        XCTAssertTrue(ImportTextError.cueTooLong(characters: 20_001, limit: 20_000).message.contains("20,001"))
    }

    // Catches: a long timed transcript losing, reordering or duplicating words when cues are merged into chunks.
    func testTimedChunkingKeepsEveryWordInOrder() throws {
        var cues: [(start: Int64?, end: Int64, speaker: String?, text: String)] = []
        for i in 0..<3_000 {
            let start = Int64(i) * 2_500
            cues.append((start, start + 2_000, i % 7 == 0 ? "B" : "A", "word\(i) tail\(i)"))
        }
        let t = try parseFile(vtt(cues))
        XCTAssertEqual(t.timing, .given)
        let joined = t.chunks.map(\.text).joined(separator: " ")
        XCTAssertEqual(joined, (0..<3_000).map { "word\($0) tail\($0)" }.joined(separator: " "))
        for chunk in t.chunks {
            XCTAssertLessThanOrEqual(chunk.endOffsetMs - chunk.startOffsetMs, 60_000)
            XCTAssertLessThanOrEqual(chunk.text.unicodeScalars.count, 800)
        }
    }
}
