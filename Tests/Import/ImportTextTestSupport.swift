import XCTest
@testable import Recap

/// Shared helpers for the IM1 tests. All fixtures are invented: no real names and no real conversations.
enum ImportTextFixtures {
    static let directory = RepoFile.url("Tests/Import/Fixtures")

    static func data(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> Data {
        do { return try Data(contentsOf: directory.appendingPathComponent(name)) } catch {
            XCTFail("missing fixture \(name): \(error)", file: file, line: line)
            return Data()
        }
    }

    static func string(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        String(decoding: data(name, file: file, line: line), as: UTF8.self)
    }

    static let utc = TimeZone(secondsFromGMT: 0)!
    static let newYork = TimeZone(identifier: "America/New_York")!
}

/// Compact view of a chunk for golden comparisons: "start-end speaker | text".
func shape(_ chunks: [ParsedChunk]) -> [String] {
    chunks.map { "\($0.startOffsetMs)-\($0.endOffsetMs) \($0.speaker ?? "-") | \($0.text)" }
}

func parseFile(_ text: String, ext: String? = nil, tz: TimeZone = ImportTextFixtures.utc) throws -> ParsedTranscript {
    try TranscriptParser.parse(fileData: Data(text.utf8), fileExtension: ext, timeZone: tz)
}

func parsePaste(_ text: String, tz: TimeZone = ImportTextFixtures.utc) throws -> ParsedTranscript {
    try TranscriptParser.parse(pastedText: text, timeZone: tz)
}

/// A WebVTT file from (start ms, end ms, speaker or nil, text) cues. `nil` start writes a block with no timing.
func vtt(_ cues: [(start: Int64?, end: Int64, speaker: String?, text: String)]) -> String {
    func stamp(_ ms: Int64) -> String {
        let h = ms / 3_600_000, m = (ms / 60_000) % 60, s = (ms / 1000) % 60, f = ms % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, f)
    }
    var out = "WEBVTT\n\n"
    for cue in cues {
        let body = cue.speaker.map { "<v \($0)>\(cue.text)" } ?? cue.text
        if let start = cue.start { out += "\(stamp(start)) --> \(stamp(cue.end))\n\(body)\n\n" } else { out += "\(body)\n\n" }
    }
    return out
}
