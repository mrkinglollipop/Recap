import XCTest
@testable import Recap

/// Slice IM1, one golden per shape. The fixtures start from the W3C WebVTT examples and are invented: no real
/// names and no real conversations. Every test names the failure it catches.
final class TranscriptParserGoldenTests: XCTestCase {
    private func parse(_ name: String, tz: TimeZone = ImportTextFixtures.utc) throws -> ParsedTranscript {
        try TranscriptParser.parse(fileData: ImportTextFixtures.data(name), fileExtension: (name as NSString).pathExtension, timeZone: tz)
    }

    // Catches: NOTE/STYLE/REGION blocks read as cues, voice tags left in the text, other tags kept, entities
    // undecoded, identifiers read as words, an hours-less stamp or a 1-hour stamp misread, a voice class lost.
    func testWebVTTW3CExample() throws {
        let t = try parse("im1-webvtt-w3c.vtt")
        XCTAssertEqual(t.format, .webvtt)
        XCTAssertEqual(t.timing, .given)
        XCTAssertFalse(t.noTimesFound)
        XCTAssertEqual(t.speakers, ["Rosa", "Theo"])
        XCTAssertEqual(shape(t.chunks), [
            "0-4000 Rosa | The kettle is already on!",
            "4000-6000 Theo | Not yet!",
            "6000-8500 Rosa | Ha!",
            "6000-8500 - | laughter",
            "60000-63000 Theo | Take your time. Really.",
            "3600500-3602000 - | - Hello world. - Yeah, hello. & welcome.",
        ])
        XCTAssertEqual(t.durationMs, 3_602_000)
        XCTAssertEqual(t.parserVersion, TranscriptParser.parserVersion)
    }

    // Catches: a "Name: " prefix (Zoom style) left in the words, and same-speaker cues 0.5 s apart not merged.
    func testZoomStyleWebVTTUsesPrefixRule() throws {
        let t = try parse("im1-webvtt-zoom.vtt")
        XCTAssertEqual(t.format, .webvtt)
        XCTAssertEqual(shape(t.chunks), [
            "5120-10000 Priya Raman | Welcome everyone, let's get started. First item is the budget.",
            "12000-15500 Tomas Lind | I sent the draft yesterday.",
        ])
        XCTAssertEqual(t.chunks[0].storedText, "Priya Raman: Welcome everyone, let's get started. First item is the budget.")
    }

    // Catches: SubRip override and style tags kept, multi-line cues not joined, cue numbers read as words, a
    // 400 ms gap not merging, a 4 s gap merging.
    func testSubRipGolden() throws {
        let t = try parse("im1-subrip.srt")
        XCTAssertEqual(t.format, .subrip)
        XCTAssertEqual(shape(t.chunks), [
            "1000-6000 - | Okay, so the plan is simple. We order the parts first, then book the crew.",
            "10000-12000 - | Sounds good to me.",
        ])
    }

    // Catches: a name-plus-time header (Otter) read as text, the header time not becoming the start, an entry not
    // lasting until the next one starts, the last entry getting no length.
    func testTimedTextHeaderGolden() throws {
        let t = try parse("im1-timed-header.txt")
        XCTAssertEqual(t.format, .timedText)
        XCTAssertEqual(t.timing, .given)
        XCTAssertEqual(t.speakers, ["Speaker 1", "Speaker 2"])
        XCTAssertEqual(shape(t.chunks), [
            "3000-7000 Speaker 1 | Thanks for joining the call today.",
            "7000-11000 Speaker 2 | Happy to be here.",
            "11000-13000 Speaker 1 | Let's go through the agenda.",
        ])
    }

    // Catches: "[M:SS] text" lines in one block read as a single paragraph; the 60 s cap not applying to timed text.
    func testTimedTextBracketGolden() throws {
        let t = try parse("im1-timed-bracket.txt")
        XCTAssertEqual(t.format, .timedText)
        XCTAssertEqual(shape(t.chunks), [
            "5000-15000 - | Welcome back to the workshop. Today we are wiring up the garden lights.",
            "15000-80000 - | First, check the transformer rating.",
            "80000-82000 - | That is all for now.",
        ])
    }

    // Catches: front matter read as text, heading marks, label emphasis or link syntax left in, the offset in the
    // front-matter date ignored (14:10 at -05:00 is 19:10 UTC), a heading becoming a speaker line.
    func testMarkdownGolden() throws {
        let t = try parse("im1-markdown.md")
        XCTAssertEqual(t.format, .markdown)
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertEqual(t.frontMatterDate, .instant(ms: 1_793_733_000_000, hadOffset: true))
        XCTAssertEqual(t.speakers, ["Priya", "Tomas"])
        XCTAssertEqual(shape(t.chunks), [
            "0-2000 - | Garden call",
            "2000-4800 Priya | We should start with the shed roof.",
            "4800-7200 Tomas | Agreed, see the quote for costs.",
            "7200-9600 Priya | I'll ask for a second quote.",
        ])
        XCTAssertFalse(t.noTimesFound, "Markdown never promised times")
    }

    // Catches: plain paragraphs merged or split, estimates not following words ÷ 2.5 per second (9 words 3.6 s,
    // 11 words 4.4 s), the file format column wrong for a file versus a paste.
    func testPlainParagraphsGolden() throws {
        let t = try parse("im1-plain.txt")
        XCTAssertEqual(t.format, .text)
        XCTAssertEqual(t.timing, .estimated)
        XCTAssertEqual(t.speakers, [])
        XCTAssertEqual(shape(t.chunks), [
            "0-3600 - | We met at the community garden on Saturday morning.",
            "3600-7200 - | Everyone agreed the shed roof needs replacing before winter.",
            "7200-11600 - | Dan said he can get a quote by Friday. Nobody objected.",
        ])
        XCTAssertNil(t.durationMs, "estimated text has no duration")
        let pasted = try TranscriptParser.parse(pastedText: ImportTextFixtures.string("im1-plain.txt"), timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(pasted.format, .paste)
        XCTAssertEqual(pasted.chunks, t.chunks)
    }

    // Catches: label lines with no blank lines between them (a Voice Memos style paste) collapsing into one
    // paragraph with the speakers lost.
    func testLabelledLinesWithoutBlankLinesSplitIntoTurns() throws {
        let t = try parse("im1-plain-labelled.txt")
        XCTAssertEqual(t.speakers, ["Priya", "Tomas"])
        XCTAssertEqual(shape(t.chunks), [
            "0-2400 Priya | Shall we start with the budget?",
            "2400-4800 Tomas | Sure. I have the numbers here.",
            "4800-6800 Priya | Great.",
        ])
    }

    // Catches: recognition by file extension instead of content (the doc: "by content, not by extension"), except
    // that ".md" does select Markdown.
    func testRecognitionIsByContentNotExtension() throws {
        let vttAsTxt = try TranscriptParser.parse(fileData: ImportTextFixtures.data("im1-webvtt-zoom.vtt"), fileExtension: "txt",
                                                  timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(vttAsTxt.format, .webvtt)
        let plainAsVtt = try TranscriptParser.parse(fileData: ImportTextFixtures.data("im1-plain.txt"), fileExtension: "vtt",
                                                    timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(plainAsVtt.format, .text)
        let plainAsMd = try TranscriptParser.parse(fileData: ImportTextFixtures.data("im1-plain.txt"), fileExtension: "MD",
                                                   timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(plainAsMd.format, .markdown)
        let srtNoExtension = try TranscriptParser.parse(fileData: ImportTextFixtures.data("im1-subrip.srt"), timeZone: ImportTextFixtures.utc)
        XCTAssertEqual(srtNoExtension.format, .subrip)
    }

    // Catches: first-match-wins order broken: a SubRip file whose text looks like a "Name: " list, or a VTT whose
    // cue text holds a timed-text header, taking the wrong shape.
    func testFirstMatchingShapeWins() throws {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\nAlice 0:05\n\n2\n00:00:03,000 --> 00:00:04,000\nBob 0:06\n\n3\n00:00:05,000 --> 00:00:06,000\nCarl 0:07\n"
        XCTAssertEqual(try parseFile(srt).format, .subrip)
        let vttWithSrtBody = "WEBVTT\n\n1\n00:00:01,000 --> 00:00:02,000\nhello\n"
        XCTAssertEqual(try parseFile(vttWithSrtBody).format, .webvtt)
    }

    // Catches: "." fractions refused in SubRip (the doc accepts both), "," refused in WebVTT, an hours-less stamp
    // refused, a fraction with fewer than 3 digits read as the wrong number of milliseconds.
    func testTimestampVariants() throws {
        let srt = "1\n00:00:01.5 --> 00:00:02.25\nfirst\n\n2\n00:00:02,25 --> 00:00:03,000\nsecond\n"
        let a = try parseFile(srt)
        XCTAssertEqual(a.format, .subrip)
        XCTAssertEqual(shape(a.chunks), ["1500-3000 - | first second"])
        let v = try parseFile("WEBVTT\n\n00:01.250 --> 00:02,500\nshort stamps\n")
        XCTAssertEqual(shape(v.chunks), ["1250-2500 - | short stamps"])
    }

    // Catches: a cue that has only tags, or a file with only comments and styles, imported as an empty recap.
    func testOnlyTagsOrOnlyCommentsIsNothingToImport() {
        for text in ["WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<i></i> <b> </b>\n",
                     "WEBVTT\n\nNOTE nothing here\n\nSTYLE\n::cue { color: red }\n",
                     "1\n00:00:01,000 --> 00:00:02,000\n<i></i>\n",
                     "---\ntitle: only front matter\n---\n"] {
            XCTAssertThrowsError(try parseFile(text), text) { XCTAssertEqual($0 as? ImportTextError, .nothingToImport) }
        }
    }

    // Catches: "No times found" not reported when a timed shape ends up untimed.
    func testNoTimesFoundFlag() throws {
        let noCues = try parseFile("WEBVTT\n\nsome text only\n\nmore text\n")
        XCTAssertEqual(noCues.format, .webvtt)
        XCTAssertEqual(noCues.timing, .estimated)
        XCTAssertTrue(noCues.noTimesFound)
        XCTAssertEqual(noCues.chunks.map(\.text), ["some text only", "more text"])
        let backwards = try parseFile("Alice 0:05\nhi\n\nBob 0:03\nyo\n\nCarl 0:01\nhey\n")
        XCTAssertEqual(backwards.format, .timedText)
        XCTAssertEqual(backwards.timing, .estimated)
        XCTAssertTrue(backwards.noTimesFound)
        XCTAssertFalse(try parseFile("just some words\n").noTimesFound)
    }

    // Catches: voice-tag edge cases: an unclosed <v>, two speakers in one cue, a "<" in prose mistaken for a tag,
    // an anonymous <v>, and entity text.
    func testWebVTTVoiceEdgeCases() throws {
        let text = """
        WEBVTT

        00:00:01.000 --> 00:00:03.000
        <v Ana>One <v Ben>Two</v> three &lt;ok&gt; a < b

        00:00:04.000 --> 00:00:05.000
        <v>anonymous voice text
        """
        let t = try parseFile(text)
        XCTAssertEqual(shape(t.chunks), [
            "1000-3000 Ana | One",
            "1000-3000 Ben | Two",
            // The unlabelled piece and the anonymous voice have no speaker and sit 1 s apart, so they merge.
            "1000-5000 - | three <ok> a < b anonymous voice text",
        ])
    }
}
