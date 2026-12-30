import XCTest
@testable import Recap

/// Deterministic generator: the same seed gives the same mutated inputs on every run and machine.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Slice IM1, robustness: mutated inputs never trap, only ever throw `ImportTextError`, and always produce a
/// transcript that satisfies the stored invariants. Every test names the failure it catches.
final class TranscriptRobustnessTests: XCTestCase {
    private static let snippets: [[UInt8]] = [
        "-->", "WEBVTT", "\n\n", "\r\n", "\r", "<v ", "</v>", "<", ">", "&amp;", "[0:05]", " 0:05", "\n\n1\n00:00:01,000 --> 00:00:02,000\n",
        "99999999999:99:99.9999999999 --> 1:00", "00:00:01.000 --> 00:00:00.500", "---\n", "...\n", "date: 2026-13-45", "date: 2026-11-03T14:10:00Z",
        ":", "Name: ", " - ", "\u{FEFF}", "\u{200B}", "\u{0}", "😀", "e\u{301}", "**", "[x](", "](", "# ", "NOTE ", "STYLE\n", "REGION\n",
        "{\\an8}", "<i>", "</i>", "<00:00:01.000>", "\u{A0}", "\t", "99999999999999999999", "-", "+", "Z",
    ].map { Array($0.utf8) }

    private static func seeds() -> [Data] {
        var out: [Data] = []
        for name in ["im1-webvtt-w3c.vtt", "im1-webvtt-zoom.vtt", "im1-subrip.srt", "im1-timed-header.txt", "im1-timed-bracket.txt",
                     "im1-markdown.md", "im1-plain.txt", "im1-plain-labelled.txt"] {
            let data = ImportTextFixtures.data(name)
            out.append(data)
            out.append(Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n").utf8))
        }
        let utf16 = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<v Ana>héllo\n".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        out.append(Data([0xFF, 0xFE] + utf16))
        out.append(Data())
        out.append(Data("WEBVTT".utf8))
        out.append(Data("---\n---".utf8))
        out.append(Data("[0:01]\n[0:02]\n[0:03]\n".utf8))
        out.append(Data("1\n00:00:99999999999,000 --> 00:00:02,000\nhi".utf8))
        return out
    }

    private static func mutate(_ seed: Data, _ rng: inout SplitMix64) -> Data {
        var bytes = [UInt8](seed)
        for _ in 0..<Int.random(in: 1...4, using: &rng) {
            let kind = Int.random(in: 0..<7, using: &rng)
            let count = bytes.count
            switch kind {
            case 0 where count > 0: // flip a byte
                bytes[Int.random(in: 0..<count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
            case 1 where count > 0: // delete a range
                let start = Int.random(in: 0..<count, using: &rng)
                bytes.removeSubrange(start..<min(count, start + Int.random(in: 1...16, using: &rng)))
            case 2: // insert random bytes
                let at = Int.random(in: 0...count, using: &rng)
                bytes.insert(contentsOf: (0..<Int.random(in: 1...8, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }, at: at)
            case 3: // insert a snippet
                bytes.insert(contentsOf: snippets.randomElement(using: &rng)!, at: Int.random(in: 0...count, using: &rng))
            case 4 where count > 0: // duplicate a range
                let start = Int.random(in: 0..<count, using: &rng)
                let slice = Array(bytes[start..<min(count, start + Int.random(in: 1...64, using: &rng))])
                bytes.insert(contentsOf: slice, at: Int.random(in: 0...count, using: &rng))
            case 5 where count > 0: // truncate
                bytes.removeSubrange(Int.random(in: 0..<count, using: &rng)...)
            case 6 where count > 0: // replace a range with a snippet
                let start = Int.random(in: 0..<count, using: &rng)
                bytes.replaceSubrange(start..<min(count, start + Int.random(in: 1...8, using: &rng)), with: snippets.randomElement(using: &rng)!)
            default: break
            }
            if bytes.count > 8_192 { bytes.removeSubrange(8_192...) }
        }
        return Data(bytes)
    }

    private func isBadScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v < 0x20 || (0x7F...0x9F).contains(v) || v == 0x200B || v == 0x200E || v == 0x200F || v == 0xFEFF || v == 0xA0 || v == 0xAD
    }

    /// The invariants every stored transcript must satisfy; returns a one-line signature of the outcome.
    private func check(_ t: ParsedTranscript, label: String) -> String {
        XCTAssertFalse(t.chunks.isEmpty, label)
        XCTAssertEqual(t.speakers, SpeakerLabels.distinct(in: t.chunks), label)
        XCTAssertLessThanOrEqual(t.wordCount, ImportTextLimits.words, label)
        XCTAssertEqual(t.chunks.reduce(0) { $0 + Chunker.wordCount($1.text) }, t.wordCount, "no word lost or invented: \(label)")
        if t.noTimesFound { XCTAssertEqual(t.timing, .estimated, label) }
        var previousStart: Int64 = 0
        var previousEnd: Int64 = 0
        for (index, chunk) in t.chunks.enumerated() {
            XCTAssertFalse(chunk.text.isEmpty, label)
            XCTAssertFalse(chunk.text.hasPrefix(" ") || chunk.text.hasSuffix(" ") || chunk.text.contains("  "), "spaces: \(label)")
            XCTAssertFalse(chunk.text.unicodeScalars.contains(where: isBadScalar), "hygiene: \(label)")
            XCTAssertFalse(chunk.speaker?.isEmpty ?? false, label)
            XCTAssertGreaterThanOrEqual(chunk.startOffsetMs, 0, label)
            XCTAssertGreaterThanOrEqual(chunk.endOffsetMs, chunk.startOffsetMs, label)
            switch t.timing {
            case .given:
                XCTAssertGreaterThanOrEqual(chunk.startOffsetMs, previousStart, "starts never go backwards: \(label)")
                previousStart = chunk.startOffsetMs
            case .estimated:
                XCTAssertEqual(chunk.startOffsetMs, index == 0 ? 0 : previousEnd, "end to end: \(label)")
                XCTAssertGreaterThanOrEqual(chunk.endOffsetMs - chunk.startOffsetMs, 2_000, label)
                previousEnd = chunk.endOffsetMs
            }
        }
        let confirmed: Int64 = 1_794_405_720_000
        let placed = t.place(at: confirmed)
        if t.timing == .estimated { XCTAssertEqual(placed.last?.endMs, confirmed, label) }
        return "\(t.format.rawValue)|\(t.timing.rawValue)|\(t.chunks.count)|\(t.wordCount)|\(t.speakers.count)|\(t.noTimesFound)"
    }

    private func run(iterations: Int, seed: UInt64) -> [String] {
        let seeds = Self.seeds()
        var rng = SplitMix64(seed: seed)
        var outcomes: [String] = []
        outcomes.reserveCapacity(iterations)
        for i in 0..<iterations {
            let input = Self.mutate(seeds[i % seeds.count], &rng)
            let label = "iteration \(i) seed \(seed)"
            do {
                if i % 5 == 4 {
                    outcomes.append("P:" + check(try TranscriptParser.parse(pastedText: String(decoding: input, as: UTF8.self),
                                                                            timeZone: ImportTextFixtures.utc), label: label))
                } else {
                    outcomes.append(check(try TranscriptParser.parse(fileData: input, fileExtension: i % 3 == 0 ? "md" : nil,
                                                                     timeZone: ImportTextFixtures.utc), label: label))
                }
            } catch let error as ImportTextError {
                outcomes.append("E:\(error)")
            } catch {
                XCTFail("\(label): only ImportTextError may escape, got \(error)")
                outcomes.append("X")
            }
        }
        return outcomes
    }

    // Catches: any trap (index out of range, overflow, force unwrap) or stray error type on hostile bytes; output
    // that breaks the stored invariants (backwards starts, empty chunks, invisible characters, lost words); a run
    // that takes long enough to slow the suite; and non-determinism (the same seed must give the same outcomes).
    func testTenThousandMutatedInputsNeverTrapAndKeepInvariants() {
        let started = Date()
        let outcomes = run(iterations: 10_000, seed: 0x1A2B_3C4D)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 20, "10,000 mutated inputs took \(elapsed) s")
        XCTAssertEqual(outcomes.count, 10_000)
        let accepted = outcomes.filter { !$0.hasPrefix("E:") && $0 != "X" }.count
        XCTAssertGreaterThan(accepted, 3_000, "the mutations should leave many inputs parseable")
        XCTAssertGreaterThan(outcomes.count - accepted, 50, "and refuse some")
        let formats = Set(outcomes.filter { !$0.hasPrefix("E:") }.map { outcome -> String in
            let body = outcome.hasPrefix("P:") ? String(outcome.dropFirst(2)) : outcome
            return String(body.split(separator: "|")[0])
        })
        XCTAssertTrue(formats.isSuperset(of: ["webvtt", "subrip", "timed-text", "markdown", "text"]), "formats seen: \(formats)")
        XCTAssertEqual(Array(run(iterations: 500, seed: 0x1A2B_3C4D)), Array(outcomes.prefix(500)), "same seed, same outcomes")
    }

    // Catches: arithmetic traps on absurd numbers in timestamps, dates and offsets.
    func testHugeNumbersDoNotOverflow() {
        let hostile = [
            "WEBVTT\n\n99999999999999999999:59:59.999 --> 99999999999999999999:59:59.999\ntext",
            "WEBVTT\n\n999999999:59:59.999 --> 999999999:59:59.999\ntext\n\n999999999:59:59.999 --> 999999999:59:59.999\nmore",
            "1\n00:00:00,000 --> 99999999999:00:00,000\nx",
            "Ana 999999999:59:59\na\n\nBen 999999999:59:59\nb\n\nCal 0:01\nc",
            "---\ndate: 9999-12-31T23:59:59.999-23:59\n---\nbody",
            "---\ndate: 0001-01-01T00:00:00+23:59\n---\nbody",
            "---\ndate: 99999999999999999999-01-01\n---\nbody",
        ]
        for text in hostile {
            do {
                let t = try parseFile(text)
                _ = t.place(at: 1_794_405_720_000)
            } catch is ImportTextError {
            } catch { XCTFail("\(text): \(error)") }
        }
    }

    // Catches: any file, network, pasteboard or clock call creeping into the parsers. IM1 is pure functions from bytes.
    func testParserSourcesMakeNoFileOrNetworkCalls() throws {
        let core = RepoFile.url("Core/Import")
        let files = ["TranscriptParser.swift", "TextDecoding.swift", "SpeakerLabels.swift", "Chunker.swift"]
        let forbidden = ["URLSession", "URLRequest", "URL(", "FileManager", "FileHandle", "Data(contentsOf", "String(contentsOf", "contentsOfFile", "NSData(contentsOf", "NSFileCoordinator", "UIPasteboard",
                         "InputStream", "OutputStream", "fopen", "NWConnection", "CFNetwork", "write(to", "Date()", "ProcessInfo", "UserDefaults",
                         "GRDB", "SwiftUI", "UIKit", "Keychain", "print(", "NSLog", "os_log", "Logger"]
        for name in files {
            let url = core.appendingPathComponent(name)
            let source: String
            do { source = try String(contentsOf: url, encoding: .utf8) } catch {
                XCTFail("cannot read \(url.path): \(error)"); continue
            }
            for (number, line) in source.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                if code.hasPrefix("import "), code != "import Foundation" { XCTFail("\(name):\(number + 1) imports \(code)") }
                for token in forbidden where code.contains(token) { XCTFail("\(name):\(number + 1) uses \(token): \(code)") }
            }
        }
    }
}
