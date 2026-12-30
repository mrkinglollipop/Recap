import XCTest
@testable import Recap

/// Slice IM1, encoding and hygiene. Every test names the failure it catches.
final class ImportTextDecodingTests: XCTestCase {
    private func utf16(_ s: String, bigEndian: Bool, bom: Bool = true) -> Data {
        var bytes: [UInt8] = bom ? (bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]) : []
        for unit in s.utf16 {
            let hi = UInt8(unit >> 8), lo = UInt8(unit & 0xFF)
            bytes += bigEndian ? [hi, lo] : [lo, hi]
        }
        return Data(bytes)
    }

    // Catches: a BOM left in the text makes the "first line is WEBVTT" test fail, so a Windows-saved VTT reads as plain.
    func testUTF8BOMIsDroppedAndShapeStillRecognized() throws {
        let data = Data([0xEF, 0xBB, 0xBF]) + ImportTextFixtures.data("im1-webvtt-zoom.vtt")
        let parsed = try TranscriptParser.parse(fileData: data, timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(parsed.format, .webvtt)
        XCTAssertEqual(parsed.chunks.first?.speaker, "Priya Raman")
    }

    // Catches: UTF-16 exports (Notepad "Unicode") read as garbage or refused, in either byte order.
    func testUTF16WithBOMDecodesBothByteOrders() throws {
        let text = "Café déjà vu — naïve résumé 😀"
        XCTAssertEqual(try TextDecoding.decode(utf16(text, bigEndian: false)), text)
        XCTAssertEqual(try TextDecoding.decode(utf16(text, bigEndian: true)), text)
        let parsed = try TranscriptParser.parse(fileData: utf16("Priya: hi there\n\nTomas: hello", bigEndian: false),
                                                timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(parsed.speakers, ["Priya", "Tomas"])
    }

    // Catches: the UTF-16 LE mark (FF FE) being taken for the start of UTF-32 LE (FF FE 00 00) or the reverse.
    func testUTF32WithBOMDecodes() throws {
        func utf32(_ s: String, bigEndian: Bool) -> Data {
            var bytes: [UInt8] = bigEndian ? [0, 0, 0xFE, 0xFF] : [0xFF, 0xFE, 0, 0]
            for scalar in s.unicodeScalars {
                let v = scalar.value
                let be = [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
                bytes += bigEndian ? be : be.reversed()
            }
            return Data(bytes)
        }
        XCTAssertEqual(try TextDecoding.decode(utf32("naïve 😀", bigEndian: false)), "naïve 😀")
        XCTAssertEqual(try TextDecoding.decode(utf32("naïve 😀", bigEndian: true)), "naïve 😀")
        // A UTF-16 LE file whose first character is NUL-adjacent still reads as UTF-16, not UTF-32.
        XCTAssertEqual(try TextDecoding.decode(utf16("A", bigEndian: false)), "A")
    }

    // Catches: a truncated or corrupt BOM'd file decoded with replacement characters instead of being refused.
    func testBrokenUTF16AndUTF8WithBOMAreRefused() {
        XCTAssertThrowsError(try TextDecoding.decode(Data([0xFF, 0xFE, 0x41, 0x00, 0x42]))) { // odd length
            XCTAssertEqual($0 as? ImportTextError, .notReadableText)
        }
        XCTAssertThrowsError(try TextDecoding.decode(Data([0xFF, 0xFE, 0x00, 0xD8, 0x41, 0x00]))) { // lone high surrogate
            XCTAssertEqual($0 as? ImportTextError, .notReadableText)
        }
        XCTAssertThrowsError(try TextDecoding.decode(Data([0xEF, 0xBB, 0xBF, 0x41, 0xC3]))) { // cut-off UTF-8
            XCTAssertEqual($0 as? ImportTextError, .notReadableText)
        }
    }

    // Catches: a Windows-1252 export refused outright (IM0 has not settled how reliable detection is; this is the
    // common case, and the gap is recorded in IM1-REPORT.md).
    func testWindows1252ExportDecodesWhenDetectionDecidesIt() throws {
        let bytes = Array("caf".utf8) + [0xE9] + Array(" au lait, the na".utf8) + [0xEF] + Array("ve host said hello".utf8)
        XCTAssertEqual(try TextDecoding.decode(Data(bytes)), "café au lait, the naïve host said hello")
    }

    // Catches: binary files (an image, a zip) "decoded" by a permissive single-byte encoding and imported as junk.
    func testBinaryAndUndecidableBytesAreRefused() {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D, 0x49, 0x48, 0x44, 0x52]
        let controlHeavy: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x41, 0x42, 0x43, 0x44]
        let nulRun = [UInt8](repeating: 0, count: 64)
        for bytes in [png, controlHeavy, nulRun, [0x9F, 0xA3, 0xB7, 0xC0, 0xD1, 0xE2, 0xF3, 0x04, 0x05]] {
            XCTAssertThrowsError(try TextDecoding.decode(Data(bytes)), "\(bytes)") {
                XCTAssertEqual($0 as? ImportTextError, .notReadableText)
            }
        }
        XCTAssertEqual(ImportTextError.notReadableText.message, "This file isn't text Recap can read.")
    }

    // Catches: an empty file reported as unreadable (it is "Nothing to import"), or a whitespace-only one imported.
    func testEmptyAndWhitespaceOnlyInputIsNothingToImport() {
        for data in [Data(), Data("   \n\n\t \r\n".utf8), Data([0xEF, 0xBB, 0xBF])] {
            XCTAssertThrowsError(try TranscriptParser.parse(fileData: data)) {
                XCTAssertEqual($0 as? ImportTextError, .nothingToImport)
            }
        }
        XCTAssertEqual(ImportTextError.nothingToImport.message, "Nothing to import.")
    }

    // Catches: Windows (CRLF) and old Mac (CR) line endings changing the parse: cue breaks, blank-line paragraphs.
    func testCRLFAndCRParseExactlyLikeLF() throws {
        for name in ["im1-webvtt-w3c.vtt", "im1-subrip.srt", "im1-timed-header.txt", "im1-plain.txt", "im1-markdown.md"] {
            let lf = ImportTextFixtures.string(name)
            let crlf = lf.replacingOccurrences(of: "\n", with: "\r\n")
            let cr = lf.replacingOccurrences(of: "\n", with: "\r")
            let expected = try parseFile(lf, ext: (name as NSString).pathExtension)
            XCTAssertEqual(try parseFile(crlf, ext: (name as NSString).pathExtension), expected, name)
            XCTAssertEqual(try parseFile(cr, ext: (name as NSString).pathExtension), expected, name)
        }
    }

    // Catches: decomposed accents left decomposed (the same word then fails to match search and the speaker rules).
    func testCleaningNormalizesToNFC() {
        let decomposed = "Cafe\u{301} Zoe\u{308}"
        XCTAssertEqual(TextDecoding.clean(decomposed), "Café Zoë")
        XCTAssertEqual(TextDecoding.clean(decomposed).unicodeScalars.count, 8)
    }

    // Catches: non-breaking spaces surviving as characters that are not spaces, so words glue together in search.
    func testCleaningReplacesNonBreakingSpaces() {
        XCTAssertEqual(TextDecoding.clean("a\u{00A0}b\u{202F}c\u{2007}d\u{3000}e"), "a b c d e")
    }

    // Catches: invisible characters (zero-width space, direction marks, BOM, soft hyphen, word joiner) and control
    // characters left in stored text, where they break matching and show as boxes. ZWNJ and ZWJ are a separate
    // test: they are dropped only where nothing but debris can sit.
    func testCleaningDropsZeroWidthAndControlCharacters() {
        XCTAssertEqual(TextDecoding.clean("a\u{200B}b\u{2060}e\u{FEFF}f\u{200E}g\u{200F}h\u{AD}i"), "abefghi")
        // U+0085 (NEL) is a line break; the other controls are dropped.
        XCTAssertEqual(TextDecoding.clean("a\u{01}b\u{07}c\u{7F}d\u{85}e\u{9F}f"), "abcd\nef")
        XCTAssertEqual(TextDecoding.clean("tab\tseparated"), "tab separated")
    }

    // Catches (C3): ZWNJ and ZWJ deleted from Persian ("می‌خواهم" fused into one run), Indic conjuncts and emoji
    // sequences (a woman-technologist split into a woman and a laptop), with nothing telling the owner. They are
    // dropped only between two ASCII characters.
    func testZeroWidthJoinersSurviveWhereTheyCarryMeaning() throws {
        let persian = "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}"
        let emoji = "\u{1F469}\u{200D}\u{1F4BB}"
        let indic = "\u{0915}\u{094D}\u{200D}\u{0937}"
        let persianAfterLatin = "iPhone\u{200C}\u{0647}\u{0627}"
        for text in [persian, emoji, indic, persianAfterLatin] {
            XCTAssertEqual(TextDecoding.clean(text), text.precomposedStringWithCanonicalMapping, text.unicodeScalars.map(\.value).description)
        }
        XCTAssertEqual(TextDecoding.clean("a\u{200C}b\u{200D}c"), "abc", "between two ASCII characters they are debris")
        let parsed = try parsePaste("Ana: \(persian) and \(emoji) done")
        XCTAssertEqual(parsed.chunks.first?.text, "\(persian) and \(emoji) done")
    }

    // Catches: runs of blank lines kept (they would make empty paragraphs) and stray spaces on blank lines.
    func testCleaningCollapsesBlankLinesAndTrims() {
        XCTAssertEqual(TextDecoding.clean("\n\n  one  \n \n\n\n\t\ntwo\n\n\n"), "one\n\ntwo")
        XCTAssertEqual(TextDecoding.clean("line one\r\n\r\n\r\n\r\nline two"), "line one\n\nline two")
    }

    // Catches: Unicode line separators treated as part of a word instead of as a line break.
    func testUnicodeLineSeparatorsBecomeNewlines() {
        XCTAssertEqual(TextDecoding.clean("one\u{2028}two\u{2029}three"), "one\ntwo\nthree")
    }

    // MARK: Review fix round 1 (C2, C6)

    // Catches (C2): a single U+FFFD that is really in valid UTF-8 (an earlier lossy export left it in a name) making
    // the whole file unreadable. A character the file holds is not a lossy conversion by Recap.
    func testReplacementCharacterInValidUnicodeIsKept() throws {
        let text = "Priya: the name was Jo\u{FFFD}l\n\nTomas: ok"
        for data in [Data(text.utf8), Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8), utf16(text, bigEndian: false)] {
            let parsed = try TranscriptParser.parse(fileData: data, timeZone: ImportTextFixtures.utc)
            XCTAssertEqual(parsed.chunks.first?.text, "the name was Jo\u{FFFD}l")
            XCTAssertEqual(parsed.speakers, ["Priya", "Tomas"])
        }
    }

    private func cp1252(_ s: String) -> Data { s.data(using: .windowsCP1252)! }

    // Catches (C6a): the usual Notepad/Word "ANSI" export (curly quotes 0x91-0x94, dashes 0x96-0x97, euro 0x80) read
    // as another encoding, where those bytes become C1 controls that the hygiene step then silently deletes
    // ("don’t" turning into "dont").
    func testWindows1252BytesInTheC1RangeDecodeToTheirCharacters() throws {
        let samples = [
            "He said it\u{2019}s \u{201C}fine\u{201D} \u{2014} \u{20AC}5, caf\u{E9}",
            "don\u{2019}t",
            "\u{2018}single\u{2019} and \u{2013} dash \u{2026}",
            String(repeating: "Priya: It\u{2019}s \u{201C}ready\u{201D} \u{2014} caf\u{E9}\n\n", count: 20),
        ]
        for sample in samples {
            let data = cp1252(sample)
            XCTAssertTrue(data.contains(where: { (0x80...0x9F).contains($0) }), "the fixture must use the 0x80...0x9F bytes")
            XCTAssertEqual(try TextDecoding.decode(data), sample)
        }
        let parsed = try TranscriptParser.parse(fileData: cp1252("Priya: don\u{2019}t say \u{201C}no\u{201D}\n\nTomas: \u{20AC}5 only"),
                                                timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(parsed.chunks.map(\.text), ["don\u{2019}t say \u{201C}no\u{201D}", "\u{20AC}5 only"])
    }

    // Catches (C6b): damaged UTF-8 (no BOM) guessed as a single-byte encoding and imported whole as "Ã©" or Cyrillic
    // garbage; bytes no real text encoding explains decoded to unrelated CJK; the unassigned Windows-1252 bytes
    // (0x81, 0x8D, 0x8F, 0x90, 0x9D) turned into controls and dropped; a Shift-JIS guess trusted on a file with no
    // BOM. Each is refused ("lossy is refused", never guessed).
    func testDamagedOrUndecidableBytesAreRefusedNotGuessed() {
        let emojiEnd = Array("Priya: Hello café, naïve résumé 😀".utf8)
        let cases: [(String, [UInt8])] = [
            ("UTF-8 cut in the middle of a character", Array(emojiEnd.dropLast(1))),
            ("UTF-8 with one stray invalid byte", Array("Priya: Hello café, naïve résumé ok ".utf8) + [0xFF] + Array(" more text here".utf8)),
            ("UTF-8 with an overlong sequence", Array("Priya: Hello café, naïve résumé ok ".utf8) + [0xC0, 0x80] + Array(" more".utf8)),
            ("bytes no encoding explains", [0x81, 0x8D, 0x8F, 0x90, 0x9D, 0x41]),
            ("Windows-1252 text with an unassigned byte", Array("caf".utf8) + [0xE9, 0x81] + Array(" and more words here".utf8)),
            ("Shift-JIS with no BOM", Array("こんにちは、今日はいい天気ですね。会議を始めましょう。".data(using: .shiftJIS)!)),
        ]
        for (name, bytes) in cases {
            XCTAssertThrowsError(try TextDecoding.decode(Data(bytes)), name) {
                XCTAssertEqual($0 as? ImportTextError, .notReadableText, name)
            }
        }
    }

    // Catches (C6c): UTF-16 without a BOM guessed as text (every second byte NUL), and valid UTF-8 that contains a
    // NUL byte accepted. Both are refused.
    func testBOMlessUTF16AndNULInUTF8AreRefused() {
        let text = "Priya: hello there\n\nTomas: hi"
        for bigEndian in [false, true] {
            XCTAssertThrowsError(try TextDecoding.decode(utf16(text, bigEndian: bigEndian, bom: false)), "bigEndian \(bigEndian)") {
                XCTAssertEqual($0 as? ImportTextError, .notReadableText)
            }
        }
        XCTAssertThrowsError(try TextDecoding.decode(Data("hello\u{0}world, a line of text\nanother line".utf8))) {
            XCTAssertEqual($0 as? ImportTextError, .notReadableText)
        }
    }

    // MARK: Review fix round 2

    // Catches (fix2, Codex): valid Windows-1252 refused because two of its bytes happen to be a valid UTF-8 pair
    // ("É…" is C9 85) while the curly apostrophe (92) makes the whole file invalid UTF-8. One accidental pair among
    // Windows-1252 stray bytes is not evidence of damaged UTF-8; only mostly-valid UTF-8 with a few bad bytes is.
    func testWindows1252WithAccidentalUTF8PairsStillDecodes() throws {
        let samples = [
            "CAF\u{C9}\u{2026} don\u{2019}t leave",
            "CAF\u{C9}\u{2026} \u{C9}T\u{C9}\u{2019}s \u{DC}\u{201D} \u{2014} don\u{2019}t leave, it\u{2019}s \u{201C}fine\u{201D}",
            "Priya: CAF\u{C9}\u{2026} don\u{2019}t leave\n\nTomas: \u{DC}\u{2019}ber ok",
        ]
        XCTAssertNotNil(String(validating: [UInt8](cp1252("CAF\u{C9}\u{2026}")), as: UTF8.self), "the fixture holds a valid UTF-8 pair")
        for sample in samples {
            let data = cp1252(sample)
            XCTAssertNil(String(validating: [UInt8](data), as: UTF8.self), "the fixture is not valid UTF-8 as a whole")
            XCTAssertEqual(try TextDecoding.decode(data), sample)
        }
        let parsed = try TranscriptParser.parse(fileData: cp1252(samples[2]), timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(parsed.chunks.map(\.text), ["CAF\u{C9}\u{2026} don\u{2019}t leave", "\u{DC}\u{2019}ber ok"])
    }
}
