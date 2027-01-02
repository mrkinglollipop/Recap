import Foundation
import GRDB

/// Keyword search over `transcript_fts` (P16). It only reads: it writes nothing and sends nothing off the phone.
///
/// Three entries share one hit query:
/// - `ownerSearch`: the search field. Every piece of the input is quoted as a plain FTS5 phrase and
///   the pieces are joined with AND; hits are grouped for the cards.
/// - `lines(for:within:limit:)`: a question's words (three characters or more, less stop words) joined
///   with OR, ranked by `bm25`, optionally limited to time spans.
/// - `lines(matchingAny:within:limit:)`: the same for terms the caller already chose.
///
/// Seconds become milliseconds once, here (R10). Only lines that are ready are read: a line of an
/// import still converting or failed is never returned.
typealias OwnerSearchResult = KeywordSearch.OwnerSearchResult

struct KeywordSearch: @unchecked Sendable {
    let database: RecapDatabase
    init(database: RecapDatabase) { self.database = database }

    /// The newest lines the owner search reads; one more is read to know whether more exist.
    static let ownerLineCap = 500

    typealias Anchor = TranscriptRepository.Anchor

    /// A matching line: its anchor, the non-merged conversation that holds it (nil when none does yet,
    /// and always nil for an import line, R118) and the import's uid (nil for a pendant line).
    struct Hit: Equatable {
        let anchor: Anchor
        let conversationID: Int64?
        let importUID: String?
    }
    /// A `[start, end)` span in wall-clock milliseconds.
    struct Span: Equatable {
        let start: Int64
        let end: Int64
        init(start: Int64, end: Int64) { self.start = start; self.end = end }
    }
    enum Scope: Equatable {
        case everything
        case spans([Span])
        /// Pendant time spans and the import lanes (by `outside_import.uid`) selected together, so a scoped
        /// untimed import is found through its lane rather than its zero-width card span.
        case scoped(spans: [Span], importUIDs: [String])
    }
    /// Opt-in exclusions for personal Ask candidates, applied to the raw chunk row before ORDER BY and LIMIT.
    /// Private ranges mirror AskKeptPrivate's intervals and kept conversation descendants (inclusive end, same lane).
    struct PersonalExclusions {
        struct Interval {
            let start: Int64
            let end: Int64?
        }
        struct ConversationRange {
            let start: Int64
            let end: Int64
            let importID: Int64?
        }
        let privateIntervals: [Interval]
        let privateConversations: [ConversationRange]
    }

    // MARK: owner search

    struct OwnerSearchResult: Equatable {
        /// Newest group first by start, then kind, then id.
        let groups: [Group]
        /// True when more than `ownerLineCap` lines match; only the newest are in `groups`.
        let moreExist: Bool
        static let empty = OwnerSearchResult(groups: [], moreExist: false)
    }
    struct Group: Equatable, Identifiable {
        enum Kind: Int, Comparable {
            case conversation = 0, importFile = 1, looseLine = 2
            static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
        }
        let id: String
        let kind: Kind
        let start: Int64
        let end: Int64
        /// Lines in time order.
        let hits: [Hit]
        let conversationID: Int64?
        let importUID: String?
        let day: String?
        /// `place.name`; nil until the owner names a place (P12).
        let placeName: String?
        /// False for an import whose recording time is unknown: the card says "Time unknown".
        let timeKnown: Bool
        /// Whether the card shows a length (a conversation, or an import with a known duration).
        let showsLength: Bool
        /// The `title` of the conversation's summary, when the row exists and has one.
        let summaryTitle: String?
        /// The earliest line of the group, for the fallback title.
        let firstLineText: String
        var title: String {
            summaryTitle ?? SearchTitle.fallback(firstLine: firstLineText, startMilliseconds: start, timeKnown: timeKnown)
        }
        var length: TimeInterval { Double(max(0, end - start)) / 1000 }
    }

    /// `includeHidden` false (Home without Show Hidden) drops lines of a hidden pendant conversation
    /// ("Not a conversation", R173), as Ask's search does: hidden conversations leave Home, and Home could not open them.
    /// `only` (HOM3) keeps lines of these conversations, for search inside Bookmarked or Hidden.
    /// Both apply before the line cap, so newer matches outside the scope can't crowd out older ones in it.
    func ownerSearch(_ input: String, includeHidden: Bool = false, only: Set<Int64>? = nil) throws -> OwnerSearchResult {
        guard let match = Self.ownerMatch(input) else { return .empty }
        if let only, only.isEmpty { return .empty }
        return try database.queue.read { db in
            // A search superseded while it waited behind other work on the shared queue never runs its SQL.
            try Task.checkCancellation()
            let rows = try Self.fetchHits(db, match: match, scope: .everything, order: .newest, limit: Self.ownerLineCap + 1,
                                          owners: OwnerFilter(only: only, dropHidden: !includeHidden))
            try Task.checkCancellation()
            let more = rows.count > Self.ownerLineCap
            return OwnerSearchResult(groups: try Self.groups(db, hits: Array(rows.prefix(Self.ownerLineCap))), moreExist: more)
        }
    }

    // MARK: scoped retrieval

    /// `limit` nil means every match (R61); 0 or less returns nothing.
    /// Cards for lines found another way (search by meaning, audit F2), built as owner search builds them, leaving out
    /// lines whose `key` is in `excluding` (those the exact search already shows).
    func groups(for hits: [Hit], excluding: Set<String> = []) throws -> [Group] {
        let kept = hits.filter { !excluding.contains(Self.key($0)) }
        guard !kept.isEmpty else { return [] }
        return try database.queue.read { try Self.groups($0, hits: kept) }
    }
    static func key(_ hit: Hit) -> String { "\(hit.anchor.segmentID)-\(hit.anchor.start)" }

    /// `includingOverlappingChunks` opts in to also reading chunks whose raw start is before a span but whose
    /// time range crosses it, bounded by `TranscriptCut.lookback`: the right-hand pieces of an owner Separate
    /// live inside their chunk's original row. `dateWindows` limits candidates to chunks whose time range can
    /// hold a line in those windows, before ORDER BY and LIMIT. Callers that do not opt in keep the exact-start rule.
    func lines(for question: String, within scope: Scope, limit: Int?, includingOverlappingChunks: Bool = false,
               dateWindows: [Span]? = nil, personalExclusions: PersonalExclusions? = nil) throws -> [Hit] {
        guard let match = Self.questionMatch(question), Self.usable(scope), Self.usable(limit) else { return [] }
        return try database.queue.read { try Self.fetchHits($0, match: match, scope: scope, order: .rank, limit: limit,
                                                             includingOverlappingChunks: includingOverlappingChunks,
                                                             dateWindows: dateWindows, personalExclusions: personalExclusions) }
    }
    /// The same read inside a write transaction the caller already holds, so it sees that transaction's own rows.
    func lines(_ db: Database, for question: String, within scope: Scope, limit: Int?,
               includingOverlappingChunks: Bool = false, dateWindows: [Span]? = nil,
               personalExclusions: PersonalExclusions? = nil) throws -> [Hit] {
        guard let match = Self.questionMatch(question), Self.usable(scope), Self.usable(limit) else { return [] }
        return try Self.fetchHits(db, match: match, scope: scope, order: .rank, limit: limit,
                                  includingOverlappingChunks: includingOverlappingChunks, dateWindows: dateWindows,
                                  personalExclusions: personalExclusions)
    }
    /// Terms the caller already chose. Stop words and short terms are kept (the caller decides); a term
    /// may hold spaces and is then one phrase.
    func lines(matchingAny terms: [String], within scope: Scope, limit: Int?) throws -> [Hit] {
        guard let match = Self.termsMatch(terms), Self.usable(scope), Self.usable(limit) else { return [] }
        return try database.queue.read { try Self.fetchHits($0, match: match, scope: scope, order: .rank, limit: limit) }
    }
    func lines(_ db: Database, matchingAny terms: [String], within scope: Scope, limit: Int?) throws -> [Hit] {
        guard let match = Self.termsMatch(terms), Self.usable(scope), Self.usable(limit) else { return [] }
        return try Self.fetchHits(db, match: match, scope: scope, order: .rank, limit: limit)
    }

    private static func usable(_ scope: Scope) -> Bool {
        switch scope {
        case .everything: return true
        case .spans(let spans): return spans.contains { $0.end > $0.start }
        case .scoped(let spans, let importUIDs):
            return spans.contains { $0.end > $0.start } || !importUIDs.isEmpty
        }
    }
    private static func usable(_ limit: Int?) -> Bool { limit.map { $0 > 0 } ?? true }

    // MARK: building the MATCH expression

    /// Every control character (Unicode category Cc, NUL included) becomes a space: FTS5 stops reading a
    /// query at a NUL and raises "unterminated string".
    static func replacingControlCharacters(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            result.append(scalar.properties.generalCategory == .control ? " " : scalar)
        }
        return String(result)
    }
    /// A letter or a digit in the sense of the `unicode61` tokenizer: categories L* and N*.
    static func hasLetterOrDigit(_ text: String) -> Bool { text.unicodeScalars.contains { isLetterOrDigit($0) } }
    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
    private static func phrase(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    /// Drops repeats, keeping order: a repeated phrase adds nothing to an AND or an OR.
    private static func unique(_ phrases: [String]) -> [String] {
        var seen = Set<String>()
        return phrases.filter { seen.insert($0.lowercased()).inserted }
    }

    /// The owner's input: whitespace pieces, each a quoted phrase, joined with AND. Nil when nothing is left.
    static func ownerMatch(_ input: String) -> String? {
        let pieces = replacingControlCharacters(input).split(whereSeparator: { $0.isWhitespace })
            .map(String.init).filter(hasLetterOrDigit)
        guard !pieces.isEmpty else { return nil }
        return unique(pieces.map(phrase)).joined(separator: " AND ")
    }
    /// A question's words, split the way `unicode61` splits text, of three characters or more, less stop words, joined with OR.
    static func questionMatch(_ question: String) -> String? {
        let words = questionWords(question)
        guard !words.isEmpty else { return nil }
        return words.map(phrase).joined(separator: " OR ")
    }
    static func termsMatch(_ terms: [String]) -> String? {
        let phrases = terms.map { replacingControlCharacters($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(hasLetterOrDigit).map(phrase)
        guard !phrases.isEmpty else { return nil }
        return unique(phrases).joined(separator: " OR ")
    }

    // MARK: words

    /// The words of a text exactly as the index sees them: the tokens of FTS5's own default `unicode61` tokenizer
    /// (the one `transcript_fts` is built with), with their place in the text. Nothing here re-implements its rules,
    /// so what separates words, and how diacritics and case fold, always agree with the index.
    struct Word: Equatable {
        /// The token the index stores: case and diacritics folded.
        let token: String
        let range: Range<String.Index>
    }
    static func words(in text: String) -> [Word] { IndexTokenizer.tokenize(text) }
    static func wordRanges(in text: String) -> [Range<String.Index>] { words(in: text).map(\.range) }
    /// Words of three characters or more (a number such as "100" counts, "42" does not; counted as `Character`s of the
    /// word as written), without stop words, once each. Repeats and stop words are compared by the index's token, so
    /// "Thé" is the stop word "the" and "Café" repeats "cafe".
    static func questionWords(_ question: String) -> [String] {
        var seen = Set<String>()
        var words: [String] = []
        for word in Self.words(in: question) {
            let written = String(question[word.range])
            guard written.count >= 3, hasLetterOrDigit(written) else { continue }
            guard !stopWords.contains(word.token), seen.insert(word.token).inserted else { continue }
            words.append(written)
        }
        return words
    }

    /// Function words that carry no meaning for a keyword match, plus the stems apostrophes leave behind
    /// ("don't" splits into "don" and "t").
    static let stopWords: Set<String> = [
        "the", "and", "for", "are", "but", "not", "you", "all", "any", "can", "had", "her", "was", "one", "our", "out",
        "has", "him", "his", "how", "its", "may", "who", "did", "let", "she", "too", "use", "that", "with", "have",
        "this", "will", "your", "from", "they", "been", "some", "when", "here", "just", "than", "them", "were", "what",
        "which", "would", "there", "their", "about", "could", "other", "these", "those", "where", "while", "being",
        "does", "doing", "into", "then", "also", "each", "only", "over", "such", "very", "more", "most", "must",
        "should", "shall", "might", "upon", "onto", "off", "own", "same", "both", "few", "why", "yet", "nor", "per", "via",
        "don", "doesn", "didn", "isn", "wasn", "aren", "weren", "won", "wouldn", "couldn", "shouldn", "hasn", "haven", "hadn",
    ]

    // MARK: the hit query

    private enum Order { case newest, rank }

    /// One query for all three entries. `transcript_fts` joins `transcript_chunk` on `rowid`, so the hit's
    /// times come from the chunk row. The span filter runs before the limit; its seek bounds carry R101's
    /// 1 ms margin and the rounded integer milliseconds decide.
    /// Owner search's filters on the conversation that holds a line (the same owner `fetchHits` reports).
    private struct OwnerFilter {
        let only: Set<Int64>?
        let dropHidden: Bool
    }
    /// The conversation holding line `t`, by the rule below: the latest pendant conversation starting at or
    /// before the line whose end is at or after it (inclusive). NULL when none does.
    private static let lineOwnerSQL = """
        (SELECT CASE WHEN o.end_time>=CAST(round(t.start_time*1000) AS INTEGER) THEN o.id END FROM conversation o
          WHERE o.state!='merged' AND o.import_id IS NULL AND o.start_time<=CAST(round(t.start_time*1000) AS INTEGER)
          ORDER BY o.start_time DESC,o.end_time DESC,o.id LIMIT 1)
        """
    private static func fetchHits(_ db: Database, match: String, scope: Scope, order: Order, limit: Int?,
                                  owners: OwnerFilter? = nil, includingOverlappingChunks: Bool = false,
                                  dateWindows: [Span]? = nil, personalExclusions: PersonalExclusions? = nil) throws -> [Hit] {
        var sql = """
            SELECT t.segment_id,
              CAST(round(t.start_time*1000) AS INTEGER) AS start_ms,
              CAST(round(t.end_time*1000) AS INTEGER) AS end_ms,
              t.text,s.import_id,i.uid AS import_uid
            FROM transcript_fts JOIN transcript_chunk t ON t.id=transcript_fts.rowid
              JOIN segment s ON s.id=t.segment_id
              LEFT JOIN outside_import i ON i.id=s.import_id
            WHERE transcript_fts MATCH ?
              AND (s.import_id IS NULL OR EXISTS(SELECT 1 FROM outside_import r WHERE r.id=s.import_id AND r.state='ready'))
            """
        var arguments: StatementArguments = [match]
        func timePredicate(_ spans: [Span], overlap: Bool) -> (predicate: String, json: String)? {
            let active = spans.filter { $0.end > $0.start }
            guard !active.isEmpty else { return nil }
            let json = "[" + active.map { "[\($0.start),\($0.end)]" }.joined(separator: ",") + "]"
            let exact = """
                (t.start_time >= (json_extract(sp.value,'$[0]') - 1)/1000.0
                  AND t.start_time < (json_extract(sp.value,'$[1]') + 1)/1000.0
                  AND CAST(round(t.start_time*1000) AS INTEGER) >= json_extract(sp.value,'$[0]')
                  AND CAST(round(t.start_time*1000) AS INTEGER) < json_extract(sp.value,'$[1]'))
                """
            let overlapping = """
                (t.start_time >= (json_extract(sp.value,'$[0]') - \(TranscriptCut.lookback) - 1)/1000.0
                  AND t.start_time < json_extract(sp.value,'$[0]')/1000.0
                  AND t.end_time > (json_extract(sp.value,'$[0]') - 1)/1000.0
                  AND CAST(round(t.start_time*1000) AS INTEGER) < json_extract(sp.value,'$[0]')
                  AND CAST(round(t.end_time*1000) AS INTEGER) > json_extract(sp.value,'$[0]'))
                """
            let predicate = overlap ? "(\(exact) OR \(overlapping))" : exact
            return (predicate, json)
        }
        switch scope {
        case .everything:
            break
        case .spans(let spans):
            if let time = timePredicate(spans, overlap: includingOverlappingChunks) {
                sql += """

                      AND EXISTS(SELECT 1 FROM json_each(?) sp WHERE \(time.predicate))
                    """
                arguments += [time.json]
            }
        case .scoped(let spans, let importUIDs):
            let time = timePredicate(spans, overlap: includingOverlappingChunks)
            let uids = Array(Set(importUIDs)).sorted()
            if let time, !uids.isEmpty {
                let uidJSON = String(decoding: try JSONEncoder().encode(uids), as: UTF8.self)
                sql += """

                      AND ((s.import_id IS NULL AND EXISTS(SELECT 1 FROM json_each(?) sp WHERE \(time.predicate)))
                        OR s.import_id IN (SELECT id FROM outside_import WHERE uid IN (SELECT value FROM json_each(?))))
                    """
                arguments += [time.json]
                arguments += [uidJSON]
            } else if let time {
                sql += """

                      AND s.import_id IS NULL
                      AND EXISTS(SELECT 1 FROM json_each(?) sp WHERE \(time.predicate))
                    """
                arguments += [time.json]
            } else if !uids.isEmpty {
                let uidJSON = String(decoding: try JSONEncoder().encode(uids), as: UTF8.self)
                sql += """

                      AND s.import_id IN (SELECT id FROM outside_import WHERE uid IN (SELECT value FROM json_each(?)))
                    """
                arguments += [uidJSON]
            } else {
                sql += "\n  AND 0"
            }
        }
        if let dateWindows {
            if let date = timePredicate(dateWindows, overlap: true) {
                sql += """

                      AND EXISTS(SELECT 1 FROM json_each(?) sp WHERE \(date.predicate))
                    """
                arguments += [date.json]
            } else {
                sql += "\n  AND 0"
            }
        }
        if let personal = personalExclusions {
            let rawStart = "CAST(round(t.start_time*1000) AS INTEGER)"
            let rawEnd = "CAST(round(t.end_time*1000) AS INTEGER)"
            sql += """

                  AND (s.import_id IS NULL OR i.local_only=0)
                  AND (s.import_id IS NOT NULL OR NOT EXISTS(SELECT 1 FROM conversation c WHERE c.id=\(lineOwnerSQL) AND NOT \(ConversationOperations.shownSQL)))
                  AND NOT EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id=t.segment_id
                    AND f.start_time<(CASE WHEN \(rawEnd)>\(rawStart) THEN \(rawEnd) WHEN \(rawStart)=9223372036854775807 THEN \(rawStart) ELSE \(rawStart)+1 END)
                    AND f.end_time>\(rawStart))
                """
            if !personal.privateIntervals.isEmpty {
                let json = "[" + personal.privateIntervals.map { "[\($0.start),\($0.end.map(String.init) ?? "null")]" }.joined(separator: ",") + "]"
                sql += """

                      AND NOT EXISTS(SELECT 1 FROM json_each(?) iv
                        WHERE json_extract(iv.value,'$[0]')<=\(rawEnd)
                          AND (json_extract(iv.value,'$[1]') IS NULL OR json_extract(iv.value,'$[1]')>\(rawStart)))
                    """
                arguments += [json]
            }
            if !personal.privateConversations.isEmpty {
                let json = "[" + personal.privateConversations.map { "[\($0.start),\($0.end),\($0.importID.map(String.init) ?? "null")]" }.joined(separator: ",") + "]"
                sql += """

                      AND NOT EXISTS(SELECT 1 FROM json_each(?) kc
                        WHERE json_extract(kc.value,'$[2]') IS s.import_id
                          AND json_extract(kc.value,'$[0]')<=\(rawEnd)
                          AND json_extract(kc.value,'$[1]')>=\(rawStart))
                    """
                arguments += [json]
            }
        }
        if let only = owners?.only {
            // An import line never belongs to a pendant conversation (R118), so it is never in the set.
            sql += "\n  AND s.import_id IS NULL AND \(lineOwnerSQL) IN (SELECT value FROM json_each(?))"
            arguments += ["[" + only.sorted().map(String.init).joined(separator: ",") + "]"]
        }
        if owners?.dropHidden == true {
            sql += "\n  AND (s.import_id IS NOT NULL OR NOT EXISTS(SELECT 1 FROM conversation c WHERE c.id=\(lineOwnerSQL) AND NOT \(ConversationOperations.shownSQL)))"
        }
        switch order {
        case .newest: sql += "\nORDER BY start_ms DESC,t.segment_id DESC,t.id DESC"
        case .rank: sql += "\nORDER BY bm25(transcript_fts),start_ms,end_ms,s.uid,t.id"
        }
        sql += "\nLIMIT ?"
        arguments += [limit ?? -1]
        let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        let owners = try db.cachedStatement(sql: """
            SELECT id,end_time FROM conversation WHERE state!='merged' AND import_id IS NULL AND start_time<=?
            ORDER BY start_time DESC,end_time DESC,id LIMIT 1
            """)
        return try rows.map { row in
            let start: Int64 = row["start_ms"], end: Int64 = row["end_ms"]
            let importID: Int64? = row["import_id"]
            var conversation: Int64?
            // An import line never maps to a pendant conversation, even when the times overlap (R118).
            // The end is inclusive: a zero-length line at a conversation's end belongs to it.
            if importID == nil, let owner = try Row.fetchOne(owners, arguments: [start]), (owner["end_time"] as Int64) >= start {
                conversation = owner["id"]
            }
            return Hit(anchor: Anchor(segmentID: row["segment_id"], start: start, end: end, quote: row["text"]),
                       conversationID: conversation, importUID: importID == nil ? nil : row["import_uid"])
        }
    }

    // MARK: grouping

    /// Groups the hits and reads each card's data in the caller's read transaction.
    private static func groups(_ db: Database, hits: [Hit]) throws -> [Group] {
        var byConversation: [Int64: [Hit]] = [:], byImport: [String: [Hit]] = [:], loose: [Hit] = []
        for hit in hits {
            if let uid = hit.importUID { byImport[uid, default: []].append(hit) }
            else if let id = hit.conversationID { byConversation[id, default: []].append(hit) }
            else { loose.append(hit) }
        }
        func ordered(_ hits: [Hit]) -> [Hit] {
            hits.sorted { ($0.anchor.start, $0.anchor.end, $0.anchor.segmentID) < ($1.anchor.start, $1.anchor.end, $1.anchor.segmentID) }
        }
        var groups: [Group] = []
        for (id, hits) in byConversation {
            guard let row = try Row.fetchOne(db, sql: "SELECT c.start_time,c.end_time,c.day,\(PlaceStore.displayNameSQL) AS name FROM conversation c LEFT JOIN place p ON p.id=c.place_id WHERE c.id=?", arguments: [id]) else { continue }
            let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            let body = try String.fetchOne(db, sql: "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
            let first = try String.fetchOne(db, sql: """
                SELECT t.text FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                WHERE t.start_time >= (? - 1)/1000.0 AND t.start_time < (? + 1)/1000.0
                  AND CAST(round(t.start_time*1000) AS INTEGER)>=? AND CAST(round(t.start_time*1000) AS INTEGER)<=?
                  AND s.import_id IS NULL
                ORDER BY CAST(round(t.start_time*1000) AS INTEGER),CAST(round(t.end_time*1000) AS INTEGER),s.uid,t.id LIMIT 1
                """, arguments: [start, end, start, end])
            groups.append(Group(id: "conversation-\(id)", kind: .conversation, start: start, end: end, hits: ordered(hits),
                conversationID: id, importUID: nil, day: row["day"], placeName: row["name"], timeKnown: true, showsLength: true,
                summaryTitle: body.flatMap(SearchTitle.summaryTitle(body:)), firstLineText: first ?? ordered(hits)[0].anchor.quote))
        }
        for (uid, hits) in byImport {
            guard let row = try Row.fetchOne(db, sql: "SELECT id,recorded_at,duration_ms,time_known FROM outside_import WHERE uid=?", arguments: [uid]) else { continue }
            let importID: Int64 = row["id"], start: Int64 = row["recorded_at"], duration: Int64 = row["duration_ms"] ?? 0
            let first = try String.fetchOne(db, sql: """
                SELECT t.text FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                WHERE s.import_id=?
                ORDER BY CAST(round(t.start_time*1000) AS INTEGER),CAST(round(t.end_time*1000) AS INTEGER),s.uid,t.id LIMIT 1
                """, arguments: [importID])
            // IM3: the import's lane conversation, once one exists, gives the card its summary title.
            let body = try String.fetchOne(db, sql: """
                SELECT s.body FROM conversation c JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE c.import_id=? AND c.state!='merged'
                """, arguments: [importID])
            groups.append(Group(id: "import-" + uid, kind: .importFile, start: start, end: start + max(0, duration), hits: ordered(hits),
                conversationID: nil, importUID: uid, day: nil, placeName: nil, timeKnown: (row["time_known"] as Int) != 0, showsLength: duration > 0,
                summaryTitle: body.flatMap(SearchTitle.summaryTitle(body:)), firstLineText: first ?? ordered(hits)[0].anchor.quote))
        }
        var seen: [String: Int] = [:]
        for hit in ordered(loose) {
            let base = "line-\(hit.anchor.segmentID)-\(hit.anchor.start)-\(hit.anchor.end)"
            seen[base, default: 0] += 1
            groups.append(Group(id: seen[base] == 1 ? base : base + "-\(seen[base]!)", kind: .looseLine, start: hit.anchor.start, end: hit.anchor.end, hits: [hit],
                conversationID: nil, importUID: nil, day: nil, placeName: nil, timeKnown: true, showsLength: false,
                summaryTitle: nil, firstLineText: hit.anchor.quote))
        }
        groups.sort { a, b in
            if a.start != b.start { return a.start > b.start }
            if a.kind != b.kind { return a.kind < b.kind }
            return a.id < b.id
        }
        return groups
    }
}

/// The title of a search card.
enum SearchTitle {
    /// The summary body is JSON; only `title` is read, and a missing, empty, generic or non-string title counts as none.
    static func summaryTitle(body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        // home1-audit: a stored generic "Conversation" counts as none too, so the card uses its own words.
        return RecapTitle.meaningful(object["title"] as? String)
    }
    /// Copies `RecapConversation`'s title rule for one line: the text up to the first `.`, `!` or `?`; a first
    /// word of exactly 40 characters stays whole; otherwise clipped to 39 on a word boundary, with "…" when
    /// words were cut. An empty result becomes `Conversation at <time>`.
    static func fallback(firstLine: String, startMilliseconds: Int64, timeKnown: Bool = true) -> String {
        let text = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentence = String(text.prefix { !".!?".contains($0) })
        let firstWord = String(sentence.prefix { !$0.isWhitespace })
        let body = firstWord.count <= 40 && firstWord.count > 39 ? firstWord : ConversationGrouping.clip(sentence, limit: 39)
        let cut = body.count < sentence.count
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return cut ? trimmed + "…" : trimmed }
        guard timeKnown else { return "Conversation" }
        return "Conversation at " + Date(timeIntervalSince1970: Double(startMilliseconds) / 1000).formatted(date: .omitted, time: .shortened)
    }
}

/// Wording and bold ranges for the results screen.
enum SearchPresentation {
    static func countLine(groups: Int, query: String) -> String {
        switch groups {
        case 0: return "No recaps mention \"\(query)\""
        case 1: return "1 recap mentions \"\(query)\""
        default: return "\(groups) recaps mention \"\(query)\""
        }
    }
    /// "Today · 9:40 AM · 14min · Back yard". An import with no known time says "Time unknown"; a length shows only when known.
    static func meta(for group: KeywordSearch.Group, now: Date = .now) -> String {
        let date = Date(timeIntervalSince1970: Double(group.start) / 1000)
        var parts = [group.timeKnown ? "\(ConversationGrouping.dayHeading(date, now: now)) · \(date.formatted(date: .omitted, time: .shortened))" : "Time unknown"]
        if group.showsLength { parts.append(DayLine.length(duration: group.length)) }
        if let place = group.placeName, !place.isEmpty { parts.append(place) }
        if group.kind == .importFile { parts.append("Imported") }
        return parts.joined(separator: " · ")
    }
    /// A line's time on its card: the clock time, or the offset into an import whose time is unknown.
    static func lineTime(_ hit: KeywordSearch.Hit, in group: KeywordSearch.Group) -> String {
        if !group.timeKnown { return recapClock(Double(hit.anchor.start - group.start) / 1000) }
        return Date(timeIntervalSince1970: Double(hit.anchor.start) / 1000).formatted(date: .omitted, time: .shortened)
    }
    static let capLine = "Showing only the newest \(KeywordSearch.ownerLineCap) matching lines."
    /// Ranges of the words in `text` that are words of `query`, ignoring case and diacritics. Not FTS5's `highlight()`.
    static func matchRanges(in text: String, query: String) -> [Range<String.Index>] {
        let wanted = Set(KeywordSearch.words(in: query).map(\.token))
        guard !wanted.isEmpty else { return [] }
        return KeywordSearch.words(in: text).filter { wanted.contains($0.token) }.map(\.range)
    }
    static func highlighted(_ text: String, query: String) -> AttributedString {
        var result = AttributedString(text)
        for range in matchRanges(in: text, query: query) {
            if let lower = AttributedString.Index(range.lowerBound, within: result), let upper = AttributedString.Index(range.upperBound, within: result) {
                result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return result
    }
}

/// The index's own tokenizer, asked directly: a private in-memory connection and FTS5's default `unicode61`
/// (`transcript_fts` is declared with no tokenizer option, so it uses the same one).
enum IndexTokenizer {
    private static let queue: DatabaseQueue? = try? DatabaseQueue()

    private final class Collected { var tokens: [(String, Int, Int)] = [] }

    static func tokenize(_ text: String) -> [KeywordSearch.Word] {
        guard !text.isEmpty, let queue else { return [] }
        let found: [(String, Int, Int)] = (try? queue.read { db in
            let tokenizer = try db.makeTokenizer(.unicode61())
            let collected = Collected()
            var bytes = Array(text.utf8CString.dropLast())   // without the trailing NUL; embedded NULs are kept
            try bytes.withUnsafeMutableBufferPointer { buffer in
                try withExtendedLifetime(collected) {
                    let context = Unmanaged.passUnretained(collected).toOpaque()
                    let code = tokenizer.tokenize(context: context, tokenization: .document, pText: buffer.baseAddress, nText: CInt(buffer.count)) { context, _, pToken, nToken, start, end in
                        guard let context, let pToken else { return 0 }
                        let token = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(pToken).assumingMemoryBound(to: UInt8.self), count: Int(nToken)), as: UTF8.self)
                        Unmanaged<Collected>.fromOpaque(context).takeUnretainedValue().tokens.append((token, Int(start), Int(end)))
                        return 0
                    }
                    if code != 0 { throw DatabaseError(resultCode: ResultCode(rawValue: code)) }
                }
            }
            return collected.tokens
        }) ?? []
        let utf8 = text.utf8
        return found.compactMap { token, start, end in
            guard start >= 0, end <= utf8.count, start <= end else { return nil }
            let lower = utf8.index(utf8.startIndex, offsetBy: start), upper = utf8.index(utf8.startIndex, offsetBy: end)
            return KeywordSearch.Word(token: token, range: lower..<upper)
        }
    }
}
