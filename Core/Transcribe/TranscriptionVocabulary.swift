import Foundation
import GRDB
import FluidAudio

/// Read at use time, including between segments in the same loaded-model pass.
/// Deletions/merges in this schema remove person rows; no tombstone or merge flag exists.
struct TranscriptionVocabulary: Equatable {
    let names: [String]
    static func read(_ database: RecapDatabase) throws -> Self {
        try database.queue.read { db in
            var names: [String] = []
            for row in try Row.fetchAll(db, sql: "SELECT name,aliases FROM person ORDER BY id") {
                names.append(row["name"])
                let aliases: String = row["aliases"]
                names += (try? JSONDecoder().decode([String].self, from: Data(aliases.utf8))) ?? []
            }
            // Topics are called threads in storage. PT1a also sets owner_named
            // when pinning, so this includes pinned and owner-created topics.
            names += try String.fetchAll(db, sql: "SELECT title FROM thread WHERE owner_named=1 ORDER BY id")
            var seen = Set<String>()
            return Self(names: names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.sorted())
        }
    }
    var context: CustomVocabularyContext {
        // Aliases remain valid spoken names, rather than renaming a nickname in output.
        // A per-term floor also applies to the acoustic rescue path, which otherwise
        // bypasses the session's similarity floor and over-corrected our fixture.
        CustomVocabularyContext(terms: names.map { CustomVocabularyTerm(text: $0, minSimilarity: 0.7) })
    }
}
