import XCTest
@testable import Recap

/// Slice IM1, hostile input at the 5 MB limit (X1, C4). A parse must finish in a stated time on the simulator:
/// `bound` seconds in a Debug build (the fixed code takes 1.5 to 3 s a file here; decoding and cleaning 5 MB is
/// most of that). Each input stays under the file limit, so only the work done after the size
/// check can slow it. Every test names the failure it catches.
final class TranscriptHostileInputTests: XCTestCase {
    /// Seconds a hostile 5 MB file may take in a Debug build on the simulator.
    private let bound = 6.0

    private final class Box<T>: @unchecked Sendable { var value: T? }

    /// Runs `work` off the test thread and fails the test, instead of hanging the suite, when it has not finished
    /// within `bound` seconds. Returns the result and how long it took.
    private func timed<T>(_ label: String, file: StaticString = #filePath, line: UInt = #line,
                          _ work: @escaping @Sendable () -> T) -> (value: T, seconds: Double)? {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            box.value = work()
            done.signal()
        }
        guard done.wait(timeout: .now() + bound) == .success, let value = box.value else {
            XCTFail("\(label) did not finish within \(bound) s", file: file, line: line)
            return nil
        }
        return (value, Date().timeIntervalSince(started))
    }

    private func outcome(_ data: Data, ext: String?) -> Result<ParsedTranscript, ImportTextError> {
        do { return .success(try TranscriptParser.parse(fileData: data, fileExtension: ext, timeZone: ImportTextFixtures.utc)) } catch {
            return .failure(error as? ImportTextError ?? .notReadableText)
        }
    }

    private func repeated(_ unit: String, toBytes total: Int = ImportTextLimits.fileBytes, prefix: String = "", suffix: String = "") -> Data {
        var data = Data(prefix.utf8)
        let chunk = Data(unit.utf8)
        let count = (total - data.count - suffix.utf8.count) / chunk.count
        data.reserveCapacity(total)
        for _ in 0..<count { data.append(chunk) }
        data.append(Data(suffix.utf8))
        XCTAssertLessThanOrEqual(data.count, total)
        return data
    }

    // Catches (X1): a Markdown file of 4,999,996 ">" followed by a word, which passes the 5 MB limit, taking
    // quadratic time (every blockquote mark removed from the front of an array, about 12.5 trillion moves).
    func testFiveMegabytesOfBlockquoteMarksParseQuickly() throws {
        let hostile = repeated(">", toBytes: 4_999_996) + Data("word".utf8)
        XCTAssertEqual(hostile.count, 4_999_999 + 1)
        let result = try XCTUnwrap(timed("5 MB of >") { self.outcome(hostile, ext: "md") })
        XCTAssertEqual(try result.value.get().chunks.map(\.text), ["word"])
        let spaced = repeated("> ", toBytes: 4_999_996) + Data("word".utf8)
        let second = try XCTUnwrap(timed("5 MB of > pairs") { self.outcome(spaced, ext: "md") })
        XCTAssertEqual(try second.value.get().chunks.map(\.text), ["word"])
    }

    // Catches (C4): "[](" repeated, so every "[" scans 2,000 scalars for a ")" that never comes (about 3.3 billion
    // comparisons); the 5 MB cap alone did not stop this cost.
    func testFiveMegabytesOfUnclosedLinksParseQuickly() throws {
        let hostile = repeated("[](", toBytes: 4_999_998)
        let result = try XCTUnwrap(timed("5 MB of [](") { self.outcome(hostile, ext: "md") })
        // One 5 MB paragraph is over the 20,000 character cue limit: the refusal comes after the work, in time.
        guard case let .failure(error) = result.value, case .cueTooLong = error else { return XCTFail("expected cueTooLong") }
    }

    // Catches (C4): "<" repeated in a WebVTT cue, every one scanning 400 scalars for a ">" that never comes, and
    // "<a" repeated (tag-shaped, no close).
    func testFiveMegabytesOfUnclosedTagsInAWebVTTCueParseQuickly() throws {
        for unit in ["<", "<a", "<v "] {
            let hostile = repeated(unit, prefix: "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n")
            let result = try XCTUnwrap(timed("5 MB of \(unit) in a cue") { self.outcome(hostile, ext: nil) })
            guard case let .failure(error) = result.value, case .cueTooLong = error else { return XCTFail("\(unit): expected cueTooLong") }
        }
    }

    // Catches (C4): "<" repeated 399 times then a ">" (every "<" has a ">" in reach but starts no tag), building a
    // 400 scalar string for each "<" in the cue reader before deciding it was not a tag.
    func testDenseTagLookalikesInAWebVTTCueParseQuickly() throws {
        let hostile = repeated(String(repeating: "<", count: 399) + ">", prefix: "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n")
        let result = try XCTUnwrap(timed("dense tag lookalikes") { self.outcome(hostile, ext: nil) })
        guard case let .failure(error) = result.value, case .cueTooLong = error else { return XCTFail("expected cueTooLong") }
    }

    // Catches (C4): SubRip override blocks "{\" repeated with no "}" (200 scalars scanned for each), and "<a" with no
    // ">" in a SubRip cue.
    func testFiveMegabytesOfUnclosedOverridesInSubRipParseQuickly() throws {
        for unit in ["{\\", "<a"] {
            let hostile = repeated(unit, prefix: "1\n00:00:00,000 --> 00:00:01,000\n")
            let result = try XCTUnwrap(timed("5 MB of \(unit) in SubRip") { self.outcome(hostile, ext: nil) })
            guard case let .failure(error) = result.value, case .cueTooLong = error else { return XCTFail("\(unit): expected cueTooLong") }
        }
    }

    // Catches (C4): the bounded scans no longer finding what they are bounded to find (a miss cache that is too
    // greedy): real links and tags that follow a long run of misses must still be stripped.
    func testMissCacheStillFindsRealMatchesAfterMisses() throws {
        let misses = String(repeating: "[](", count: 2_000)
        let md = try parseFile(misses + "\n\nsee [the plan](https://example.com/p) and ![chart](https://example.com/c.png)", ext: "md")
        XCTAssertEqual(md.chunks.last?.text, "see the plan and chart")
        let cue = "<c>" + String(repeating: "<", count: 3_000) + "<v Ana>kept words</v><b>bold</b>"
        let t = try parseFile("WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n" + cue)
        XCTAssertEqual(t.chunks.suffix(2).map { "\($0.speaker ?? "-"):\($0.text)" }, ["Ana:kept words", "-:bold"])
        XCTAssertEqual(try parseFile("1\n00:00:00,000 --> 00:00:01,000\n" + String(repeating: "{\\", count: 500) + "{\\an8}shown <i>now</i>").chunks.last?.text.hasSuffix("shown now"), true)
    }
}
