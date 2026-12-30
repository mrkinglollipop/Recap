import Foundation
import GRDB

/// CTXI2: a conversation's photos. No photo is ever copied: Recap keeps only `localIdentifier`s, on the
/// conversation's recap row (`summary`):
/// - `photo_ids`: the photos sent to Claude with this recap (a JSON array; NULL when none went), kept with
///   the recap in Versions (`recap_version.photo_ids`);
/// - `hidden_photo_ids`: the photos the owner hid from this recap (a JSON array; NULL for none).
/// The strip is matched again each time a recap opens, so a photo deleted in Photos leaves it. Backups
/// carry the identifiers as plain strings; on another phone they don't resolve and the strip re-matches.
enum ConversationPhotos {
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE summary ADD COLUMN photo_ids TEXT;
            ALTER TABLE summary ADD COLUMN hidden_photo_ids TEXT;
            ALTER TABLE recap_version ADD COLUMN photo_ids TEXT;
            """)
    }

    /// The conversation as the matcher sees it, and every conversation whose window overlaps its window
    /// (they compete for the photos in the margins). Nil for an import, a merged row or an unknown id.
    static func spans(_ db: Database, conversation id: Int64) throws -> (span: PhotoMatcher.Span, others: [PhotoMatcher.Span])? {
        let select = """
            SELECT c.id,c.start_time,c.end_time,p.lat,p.lon FROM conversation c LEFT JOIN place p ON p.id=c.place_id
            WHERE c.state!='merged' AND c.import_id IS NULL
            """
        func span(_ row: Row) -> PhotoMatcher.Span {
            PhotoMatcher.Span(id: row["id"], start: row["start_time"], end: row["end_time"], latitude: row["lat"], longitude: row["lon"])
        }
        guard let row = try Row.fetchOne(db, sql: select + " AND c.id=?", arguments: [id]) else { return nil }
        let target = span(row)
        let others = try Row.fetchAll(db, sql: select + " AND c.id!=? AND c.start_time<=? AND c.end_time>=? ORDER BY c.start_time,c.id",
                                      arguments: [id, target.window.upperBound + PhotoMatcher.before, target.window.lowerBound - PhotoMatcher.after]).map(span)
        return (target, others)
    }

    static func hidden(_ db: Database, conversation id: Int64) throws -> Set<String> {
        Set(decode(try String.fetchOne(db, sql: "SELECT hidden_photo_ids FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])))
    }

    /// The owner's "Hide from recap". Only the identifier is kept. False when the conversation has no recap row.
    @discardableResult
    static func hide(_ db: Database, conversation id: Int64, photo: String) throws -> Bool {
        var ids = decode(try String.fetchOne(db, sql: "SELECT hidden_photo_ids FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]))
        guard !ids.contains(photo) else { return true }
        ids.append(photo)
        try db.execute(sql: "UPDATE summary SET hidden_photo_ids=? WHERE scope='conversation' AND scope_key=?", arguments: [encode(ids), String(id)])
        return db.changesCount > 0
    }

    /// The photos Claude saw when this recap was written; empty when none went.
    static func sent(_ db: Database, conversation id: Int64) throws -> [String] {
        decode(try String.fetchOne(db, sql: "SELECT photo_ids FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]))
    }

    /// What matching needs from the database, read without touching the photo library, so the recap page can
    /// ask Photos after its read is done (a slow Photos fetch must never hold a database connection).
    struct MatchInput: Sendable {
        let span: PhotoMatcher.Span
        let others: [PhotoMatcher.Span]
        let hidden: Set<String>
        var window: ClosedRange<Int64> { span.window }
        /// The strip's photos from the library's candidates for `window`.
        func photos(from candidates: [PhotoCandidate]) -> [PhotoCandidate] {
            PhotoMatcher.photos(for: span, others: others, from: candidates, hidden: hidden)
        }
    }

    /// Nil for an import, a merged row or an unknown id.
    static func matchInput(_ db: Database, conversation id: Int64) throws -> MatchInput? {
        guard let spans = try spans(db, conversation: id) else { return nil }
        return MatchInput(span: spans.span, others: spans.others, hidden: try hidden(db, conversation: id))
    }

    /// Every photo the strip shows for this conversation, in the order they were taken, without the hidden ones.
    static func matched(_ db: Database, conversation id: Int64, library: PhotoLibraryReading) throws -> [PhotoCandidate] {
        guard library.canRead, let input = try matchInput(db, conversation: id) else { return [] }
        let window = input.window
        return input.photos(from: library.candidates(from: window.lowerBound, to: window.upperBound))
    }

    /// The photos Claude sees with this conversation's recap: at most six, spread across its time.
    static func forClaude(_ db: Database, conversation id: Int64, library: PhotoLibraryReading) throws -> [PhotoCandidate] {
        guard let spans = try spans(db, conversation: id) else { return [] }
        return PhotoMatcher.spread(try matched(db, conversation: id, library: library), start: spans.span.start, end: spans.span.end)
    }

    static func encode(_ ids: [String]) -> String? {
        guard !ids.isEmpty, let data = try? JSONEncoder().encode(ids) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    static func decode(_ text: String?) -> [String] {
        guard let text, let ids = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) else { return [] }
        return ids
    }
}
