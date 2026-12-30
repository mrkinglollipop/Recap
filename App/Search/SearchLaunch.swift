import Foundation
import GRDB

/// Where the search screen gets its database, and the DEBUG-only sample launch flag.
enum SearchLaunch {
    /// `-RecapSampleSearch <term>`: sample day, with the search screen open and `<term>` already searched.
    static var sampleTerm: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "RecapSampleSearch")
        #else
        nil
        #endif
    }
    /// `-RecapSampleSearchOpen <N>` (with `-RecapSampleSearch`): after the sample search runs, open its Nth matching line,
    /// as a tap on it would, so a screenshot can show the recap scrolled to and marked at that line.
    static func takeSampleOpen() -> Int? {
        #if DEBUG
        guard !sampleOpenTaken, UserDefaults.standard.object(forKey: "RecapSampleSearchOpen") != nil else { return nil }
        sampleOpenTaken = true
        return UserDefaults.standard.integer(forKey: "RecapSampleSearchOpen")
        #else
        return nil
        #endif
    }
    private static var sampleOpenTaken = false
    private static var sampleTermTaken = false
    /// The sample term, once: the screen that opens at launch takes it, and a later open starts empty.
    static func takeSampleTerm() -> String? {
        guard !sampleTermTaken, let term = sampleTerm else { return nil }
        sampleTermTaken = true
        return term
    }
    /// The app's database for a real launch, or the in-memory sample for a sample launch. Nil when storage failed to open.
    static func keywordSearch(sample: Bool) -> KeywordSearch? {
        #if DEBUG
        if sample { return sampleSearch }
        #endif
        guard case .success(let storage) = RecapStorage.shared else { return nil }
        return KeywordSearch(database: storage.database)
    }

    #if DEBUG
    private static let sampleSearch: KeywordSearch? = try? makeSampleSearch(
        conversations: DemoLibrary.active ? DemoLibrary.conversations() : RecapSampleDay.conversations())

    /// Home's sample cards and sparse transcript lines, written as real rows. The supplied
    /// recap bounds stay intact; rebuilding them from the sample lines would shorten the cards.
    static func makeSampleSearch(conversations: [RecapConversation] = RecapSampleDay.conversations()) throws -> KeywordSearch {
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write { db in
            for conversation in conversations {
                // Sample transcripts are sparse; Home's card owns the complete recap span.
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day) VALUES(?,?,?)",
                    arguments: [conversation.startMilliseconds, conversation.endMilliseconds,
                                DayLine.dayKey(for: conversation.start, timeZone: .current)])
                for line in conversation.lines {
                    try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(?,?,?)",
                                   arguments: [line.segmentID, Double(conversation.startMilliseconds) / 1000, "sample-segment-\(line.segmentID)"])
                    try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'sample')",
                                   arguments: [line.segmentID, line.start, line.end, line.text])
                }
            }
        }
        return KeywordSearch(database: database)
    }
    #endif
}
