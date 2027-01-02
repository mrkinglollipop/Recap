import Foundation
import GRDB

/// Retrieves a small, ranked set of current transcript lines for a personal Ask question without tools,
/// network access or the shared Ask prompt's broader database view.
struct OwnModelAskEvidence {
    static let passageLimit = 10
    struct Passage: Equatable, Sendable {
        let anchor: AskStore.Anchor
        let label: String
    }

    /// The one label a previously cited passage may keep without being derived from its current line.
    static let earlierCitedLabel = "Earlier cited passage"

    fileprivate struct Pass {
        let text: String
        let tier: Int
        let spans: [KeywordSearch.Span]?
    }

    let database: RecapDatabase

    init(database: RecapDatabase) {
        self.database = database
    }

    /// Current transcript passages in the question's scope, using the previous exchange only as context.
    /// Every returned anchor is a whole current transcript line; no snippet or stale coordinate is invented.
    func retrieve(_ db: Database, question: String, scope: AskStore.Scope,
                  previousQuestion: String?, previousAnswer: String?, previousSources: [AskStore.Anchor],
                  timeZone: TimeZone, conversationIDs: [Int64] = []) throws -> [Passage] {
        let kept = try AskKeptPrivate(db)
        let lookup = EvidenceLookup(database: database, db: db, kept: kept)
        let resolvedScope = try resolveScope(db, scope: scope, kept: kept, conversationIDs: conversationIDs)
        guard !resolvedScope.isEmpty else { return [] }

        let prior = try Self.previousPassages(previousSources, lookup: lookup, scope: resolvedScope)
        guard prior.count < evidenceMaxPassages else { return Array(prior.prefix(evidenceMaxPassages)) }
        let searchSlots = evidenceMaxPassages - prior.count
        let priorKeys = Set(prior.map { AnchorKey($0.anchor) })

        let currentTerms = KeywordSearch.questionWords(question)
        let previousQ = previousQuestion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousA = previousAnswer?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPrevious = !(previousQ?.isEmpty ?? true) || !(previousA?.isEmpty ?? true)
        let referential = Self.containsReferential(question)
        let strongContext = hasPrevious && (currentTerms.isEmpty || (referential && currentTerms.count <= 1))

        var dateFilter = Self.dayFilter(in: question, timeZone: timeZone)
        if dateFilter == nil, strongContext, let previousQ {
            dateFilter = Self.dayFilter(in: previousQ, timeZone: timeZone)
        }

        let personText: String
        if strongContext, let previousQ { personText = question + " " + previousQ } else { personText = question }
        let people = try Self.mentionedPeople(db, in: personText)
        let personConversations = try Self.linkedConversations(db, people: people)
        let boostSpans = try Self.boostSpans(db, conversations: personConversations, scope: resolvedScope)

        let keyword = KeywordSearch(database: database)
        let personalExclusions = KeywordSearch.PersonalExclusions(
            privateIntervals: kept.intervals.map { KeywordSearch.PersonalExclusions.Interval(start: $0.start, end: $0.end) },
            privateConversations: kept.conversations.map {
                KeywordSearch.PersonalExclusions.ConversationRange(start: $0.start, end: $0.end, importID: $0.importID)
            })
        var best: [AnchorKey: (line: ResolvedEvidenceLine, score: Int)] = [:]
        var newCount = 0

        func run(_ passes: [Pass]) throws {
            // Only personal scopes (not .everything, whose ranking stays frozen) opt in to overlapping raw
            // chunks, so a right-hand Separate piece can be found and checked by its resolved line instead
            // of being rejected through the parent chunk's owner before resolution.
            let useOverlappingLookup = !resolvedScope.isEverything
            let dateWindows: [KeywordSearch.Span]? = try dateFilter.map { try $0.prefilterWindows(in: db) }
            for pass in passes.sorted(by: { $0.tier > $1.tier }) {
                guard newCount < searchSlots else { return }
                let within = pass.spans.map { KeywordSearch.Scope.spans($0) } ?? resolvedScope.keywordScope
                let hits = try keyword.lines(db, for: pass.text, within: within, limit: evidenceCandidateLimit,
                                             includingOverlappingChunks: useOverlappingLookup,
                                             dateWindows: dateWindows, personalExclusions: personalExclusions)
                let queryTokens = Set(KeywordSearch.words(in: pass.text).map(\.token))
                for (rank, hit) in hits.enumerated() {
                    guard newCount < searchSlots else { break }
                    if !useOverlappingLookup, !resolvedScope.allows(hit) { continue }
                    let lines = try lookup.resolveHit(hit, queryTokens: queryTokens)
                    for line in lines {
                        guard resolvedScope.allows(line) else { continue }
                        if let dateFilter, !dateFilter.matches(line.anchor.startTime) { continue }
                        let score = pass.tier - rank
                        let key = AnchorKey(line.anchor)
                        if let existing = best[key], existing.score >= score { continue }
                        if best[key] == nil, !priorKeys.contains(key) {
                            // A matching prior citation keeps its rank but has already reserved its own slot.
                            guard newCount < searchSlots else { continue }
                            newCount += 1
                        }
                        best[key] = (line, score)
                    }
                }
            }
        }

        var primary: [Pass] = []
        if !currentTerms.isEmpty {
            if let boostSpans {
                primary.append(Pass(text: question, tier: 7_000_000, spans: boostSpans))
            }
            primary.append(Pass(text: question, tier: 5_000_000, spans: nil))
        }
        if strongContext {
            if let pass = Self.questionPass(previousQ, tier: 6_000_000) { primary.append(pass) }
            if let pass = Self.answerPass(previousA, tier: 5_500_000) { primary.append(pass) }
        }
        try run(primary)

        if best.isEmpty, hasPrevious, !strongContext {
            if dateFilter == nil, let previousQ {
                dateFilter = Self.dayFilter(in: previousQ, timeZone: timeZone)
            }
            var context: [Pass] = []
            if let pass = Self.questionPass(previousQ, tier: 4_000_000) { context.append(pass) }
            if let pass = Self.answerPass(previousA, tier: 3_000_000) { context.append(pass) }
            try run(context)
        }

        let ordered = best.values.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let a = lhs.line.anchor, b = rhs.line.anchor
            if a.startTime != b.startTime { return a.startTime < b.startTime }
            if a.endTime != b.endTime { return a.endTime < b.endTime }
            if a.segmentID != b.segmentID { return a.segmentID < b.segmentID }
            return a.quote < b.quote
        }

        var passages: [Passage] = []
        var seen = Set<AnchorKey>()
        for item in ordered {
            let key = AnchorKey(item.line.anchor)
            guard seen.insert(key).inserted else { continue }
            passages.append(Passage(anchor: item.line.anchor, label: try lookup.label(for: item.line, timeZone: timeZone)))
        }
        for passage in prior where passages.count < evidenceMaxPassages {
            if seen.insert(AnchorKey(passage.anchor)).inserted { passages.append(passage) }
        }
        return passages
    }

    /// True only when the anchor's exact quote and millisecond coordinates are a current transcript line,
    /// in a shown (non-hidden) conversation or a ready import, not kept private and not forgotten.
    func isEligible(_ db: Database, anchor: AskStore.Anchor, kept: AskKeptPrivate) throws -> Bool {
        try eligibleAnchor(db, segment: anchor.segmentID, start: anchor.startTime, end: anchor.endTime,
                           quote: anchor.quote, kept: kept) != nil
    }

    /// Span-only provenance check: the same coordinates with no persisted quote must name one current
    /// transcript line. Returns that line with its current quote, or nil when it is no longer eligible.
    func eligibleAnchor(_ db: Database, segment: Int64, start: Int64, end: Int64,
                        kept: AskKeptPrivate) throws -> AskStore.Anchor? {
        try eligibleAnchor(db, segment: segment, start: start, end: end, quote: nil, kept: kept)
    }

    func isEligibleSpan(_ db: Database, segment: Int64, start: Int64, end: Int64,
                        kept: AskKeptPrivate) throws -> Bool {
        try eligibleAnchor(db, segment: segment, start: start, end: end, quote: nil, kept: kept) != nil
    }

    /// Rechecks a whole prepared evidence set with one transcript cache and one scope resolution.
    /// A prior-source passage may keep the stable `earlierCitedLabel`; every other label must match
    /// what the current time, import metadata and live speaker label produce.
    func checkPassages(_ db: Database, passages: [Passage], scope: AskStore.Scope, kept: AskKeptPrivate,
                       timeZone: TimeZone, conversationIDs: [Int64] = []) throws -> Bool {
        guard !passages.isEmpty else { return true }
        let lookup = EvidenceLookup(database: database, db: db, kept: kept)
        let resolvedScope = try resolveScope(db, scope: scope, kept: kept, conversationIDs: conversationIDs)
        guard !resolvedScope.isEmpty else { return false }
        for passage in passages {
            guard let line = try lookup.resolveExact(segment: passage.anchor.segmentID, start: passage.anchor.startTime,
                                                     end: passage.anchor.endTime, quote: passage.anchor.quote),
                  resolvedScope.allows(line) else { return false }
            if passage.label == Self.earlierCitedLabel { continue }
            guard try lookup.label(for: line, timeZone: timeZone) == passage.label else { return false }
        }
        return true
    }

    /// Resolves stored history spans in order with one transcript cache and one scope resolution.
    /// Returns nil when any span is no longer a current, shown, in-scope line.
    func eligibleAnchors(_ db: Database, spans: [AnchorKey], scope: AskStore.Scope,
                         kept: AskKeptPrivate, conversationIDs: [Int64] = []) throws -> [AskStore.Anchor]? {
        guard !spans.isEmpty else { return [] }
        let lookup = EvidenceLookup(database: database, db: db, kept: kept)
        let resolvedScope = try resolveScope(db, scope: scope, kept: kept, conversationIDs: conversationIDs)
        guard !resolvedScope.isEmpty else { return nil }
        var anchors: [AskStore.Anchor] = []
        anchors.reserveCapacity(spans.count)
        for span in spans {
            guard let line = try lookup.resolveExact(segment: span.segmentID, start: span.start, end: span.end, quote: nil),
                  resolvedScope.allows(line) else { return nil }
            anchors.append(line.anchor)
        }
        return anchors
    }

    func scopeAllowed(_ db: Database, scope: AskStore.Scope, kept: AskKeptPrivate,
                      conversationIDs: [Int64]) throws -> Bool {
        switch scope {
        case .conversation:
            return try !resolveScope(db, scope: scope, kept: kept, conversationIDs: conversationIDs).isEmpty
        case .topic(let id):
            return !kept.topicIDs.contains(id)
        case .person, .everything:
            return true
        }
    }

    private func eligibleAnchor(_ db: Database, segment: Int64, start: Int64, end: Int64,
                                quote: String?, kept: AskKeptPrivate) throws -> AskStore.Anchor? {
        let lookup = EvidenceLookup(database: database, db: db, kept: kept)
        return try lookup.resolveExact(segment: segment, start: start, end: end, quote: quote)?.anchor
    }
}

private let evidenceMaxPassages = OwnModelAskEvidence.passageLimit
private let evidenceCandidateLimit = 32
private let evidenceMaxTranscriptReads = 24

fileprivate extension OwnModelAskEvidence {
    static func previousPassages(_ sources: [AskStore.Anchor], lookup: EvidenceLookup,
                                 scope: ScopeResolution) throws -> [Passage] {
        var passages: [Passage] = []
        var seen = Set<AnchorKey>()
        for source in sources {
            guard passages.count < evidenceMaxPassages else { break }
            guard let line = try lookup.resolveExact(segment: source.segmentID, start: source.startTime,
                                                     end: source.endTime, quote: source.quote),
                  scope.allows(line), seen.insert(AnchorKey(line.anchor)).inserted else { continue }
            passages.append(Passage(anchor: line.anchor, label: earlierCitedLabel))
        }
        return passages
    }

    static func questionPass(_ text: String?, tier: Int) -> Pass? {
        guard let text, !text.isEmpty, KeywordSearch.questionMatch(text) != nil else { return nil }
        return Pass(text: String(text.prefix(500)), tier: tier, spans: nil)
    }

    static func answerPass(_ text: String?, tier: Int) -> Pass? {
        guard let text, !text.isEmpty else { return nil }
        let clipped = String(text.prefix(400))
        guard KeywordSearch.questionMatch(clipped) != nil else { return nil }
        return Pass(text: clipped, tier: tier, spans: nil)
    }

    private static let referentialTokens: Set<String> = [
        "that", "those", "this", "these", "it", "they", "them", "their", "there", "then",
        "he", "she", "him", "her", "his", "such", "same", "again", "one", "former", "latter"
    ]

    static func containsReferential(_ text: String) -> Bool {
        KeywordSearch.words(in: text).contains { referentialTokens.contains($0.token) }
    }

    static func mentionedPeople(_ db: Database, in text: String) throws -> [Int64] {
        let tokens = KeywordSearch.words(in: text).map(\.token)
        guard !tokens.isEmpty else { return [] }
        let rows = try Row.fetchAll(db, sql: "SELECT id,name FROM person WHERE is_self=0 ORDER BY id")
        var ids: [Int64] = []
        for row in rows {
            let name: String = row["name"]
            let nameTokens = KeywordSearch.words(in: name).map(\.token)
            guard !nameTokens.isEmpty, containsSequence(tokens, nameTokens) else { continue }
            ids.append(row["id"])
        }
        return ids
    }

    private static func containsSequence(_ tokens: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, tokens.count >= needle.count else { return false }
        for start in 0...(tokens.count - needle.count) {
            if tokens[start..<(start + needle.count)].elementsEqual(needle) { return true }
        }
        return false
    }

    static func linkedConversations(_ db: Database, people: [Int64]) throws -> Set<Int64> {
        guard !people.isEmpty else { return [] }
        let placeholders = people.map { _ in "?" }.joined(separator: ",")
        let sql = """
            SELECT DISTINCT c.id FROM conversation c
            WHERE c.state!='merged' AND \(ConversationOperations.shownSQL) AND (
              c.id IN (SELECT conversation_id FROM conversation_person WHERE person_id IN (\(placeholders)))
              OR c.id IN (SELECT conversation_id FROM item WHERE person_id IN (\(placeholders))
                AND owner_state!='dropped' AND dup_of IS NULL AND conversation_id IS NOT NULL)
            ) ORDER BY c.id
            """
        return Set(try Int64.fetchAll(db, sql: sql, arguments: StatementArguments(people + people)))
    }

    static func boostSpans(_ db: Database, conversations: Set<Int64>, scope: ScopeResolution) throws -> [KeywordSearch.Span]? {
        let allowed = scope.allowedConversationIDs.map { conversations.intersection($0) } ?? conversations
        guard !allowed.isEmpty else { return nil }
        let spans = try conversationSpans(db, ids: Array(allowed))
        return spans.isEmpty ? nil : spans
    }

    static func conversationSpans(_ db: Database, ids: [Int64]) throws -> [KeywordSearch.Span] {
        guard !ids.isEmpty else { return [] }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.start_time,c.end_time FROM conversation c
            WHERE c.id IN (\(placeholders)) AND c.state!='merged' AND \(ConversationOperations.shownSQL)
            ORDER BY c.start_time,c.end_time,c.id
            """, arguments: StatementArguments(ids))
        var seen = Set<AnchorKey>()
        var spans: [KeywordSearch.Span] = []
        for row in rows {
            let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
            let inclusiveEnd = end == Int64.max ? end : end + 1
            guard inclusiveEnd > start else { continue }
            let key = AnchorKey(.init(segmentID: 0, startTime: start, endTime: inclusiveEnd, quote: ""))
            guard seen.insert(key).inserted else { continue }
            spans.append(.init(start: start, end: inclusiveEnd))
        }
        return spans
    }

    func resolveScope(_ db: Database, scope: AskStore.Scope, kept: AskKeptPrivate,
                      conversationIDs: [Int64]) throws -> ScopeResolution {
        let visibleImport = "(c.import_id IS NULL OR i.local_only=0)"
        switch scope {
        case .everything:
            return .everything
        case .conversation(let start, let end):
            let rows: [Row]
            if conversationIDs.isEmpty {
                // Span-only fallback: never widen to every row sharing the outer span. Refuse when no
                // single visible lane/row matches, so an import and a pendant with the same card span
                // cannot leak into each other.
                let matching = try Row.fetchAll(db, sql: """
                    SELECT c.id,c.start_time,c.end_time,c.import_id,i.uid AS import_uid
                    FROM conversation c LEFT JOIN outside_import i ON i.id=c.import_id
                    WHERE c.start_time=? AND c.end_time=? AND c.state!='merged'
                      AND \(ConversationOperations.shownSQL) AND \(visibleImport)
                    ORDER BY c.id
                    """, arguments: [start, end])
                guard matching.count == 1 else { return .empty }
                rows = matching
            } else {
                // Use the exact builder rows the page identifies, for pendant and import lanes alike.
                let ids = Array(Set(conversationIDs)).sorted()
                rows = try Row.fetchAll(db, sql: """
                    SELECT c.id,c.start_time,c.end_time,c.import_id,i.uid AS import_uid
                    FROM conversation c LEFT JOIN outside_import i ON i.id=c.import_id
                    WHERE c.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
                      AND c.state!='merged' AND \(ConversationOperations.shownSQL)
                      AND \(visibleImport)
                    ORDER BY c.id
                    """, arguments: StatementArguments(ids))
            }
            return ScopeResolution(rows: rows.filter {
                !kept.covers(start: $0["start_time"], end: $0["end_time"], importID: $0["import_id"])
            })
        case .topic(let id):
            if kept.topicIDs.contains(id) { return .empty }
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id,c.start_time,c.end_time,c.import_id,i.uid AS import_uid
                FROM conversation c LEFT JOIN outside_import i ON i.id=c.import_id
                WHERE c.state!='merged' AND \(ConversationOperations.shownSQL) AND \(visibleImport) AND (
                  EXISTS(SELECT 1 FROM conversation_thread WHERE conversation_id=c.id AND thread_id=?)
                  OR EXISTS(SELECT 1 FROM item WHERE conversation_id=c.id AND thread_id=?
                    AND owner_state!='dropped' AND dup_of IS NULL)
                ) ORDER BY c.id
                """, arguments: [id, id])
            return ScopeResolution(rows: rows)
        case .person(let id):
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id,c.start_time,c.end_time,c.import_id,i.uid AS import_uid
                FROM conversation c LEFT JOIN outside_import i ON i.id=c.import_id
                WHERE c.state!='merged' AND \(ConversationOperations.shownSQL) AND \(visibleImport) AND (
                  EXISTS(SELECT 1 FROM conversation_person WHERE conversation_id=c.id AND person_id=?)
                  OR EXISTS(SELECT 1 FROM item WHERE conversation_id=c.id AND person_id=?
                    AND owner_state!='dropped' AND dup_of IS NULL)
                ) ORDER BY c.id
                """, arguments: [id, id])
            return ScopeResolution(rows: rows)
        }
    }

    fileprivate struct ScopeResolution {
        let isEverything: Bool
        let allowedConversationIDs: Set<Int64>?
        let allowedImportUIDs: Set<String>
        let spans: [KeywordSearch.Span]

        static let everything = ScopeResolution(isEverything: true, allowedConversationIDs: nil,
                                               allowedImportUIDs: [], spans: [])
        static let empty = ScopeResolution(isEverything: false, allowedConversationIDs: [],
                                          allowedImportUIDs: [], spans: [])

        init(isEverything: Bool, allowedConversationIDs: Set<Int64>?, allowedImportUIDs: Set<String>,
             spans: [KeywordSearch.Span]) {
            self.isEverything = isEverything
            self.allowedConversationIDs = allowedConversationIDs
            self.allowedImportUIDs = allowedImportUIDs
            self.spans = spans
        }

        init(rows: [Row]) {
            var ids = Set<Int64>()
            var imports = Set<String>()
            var built: [KeywordSearch.Span] = []
            var seen = Set<String>()
            for row in rows {
                let id: Int64 = row["id"]
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
                ids.insert(id)
                if let uid: String = row["import_uid"] { imports.insert(uid) }
                // Import lanes are searched by their outside_import identity, never by their card span:
                // an untimed text import's card is zero-width after its chunks end.
                let importID: Int64? = row["import_id"]
                guard importID == nil else { continue }
                let inclusiveEnd = end == Int64.max ? end : end + 1
                guard inclusiveEnd > start else { continue }
                let spanKey = "\(start)-\(inclusiveEnd)"
                guard seen.insert(spanKey).inserted else { continue }
                built.append(.init(start: start, end: inclusiveEnd))
            }
            isEverything = false
            allowedConversationIDs = ids
            allowedImportUIDs = imports
            spans = built
        }

        var isEmpty: Bool {
            if isEverything { return false }
            return allowedConversationIDs?.isEmpty ?? true
        }

        var keywordScope: KeywordSearch.Scope {
            if isEverything { return .everything }
            return .scoped(spans: spans, importUIDs: allowedImportUIDs.sorted())
        }

        func allows(_ hit: KeywordSearch.Hit) -> Bool {
            if isEverything { return true }
            if let id = hit.conversationID { return allowedConversationIDs?.contains(id) ?? false }
            if let uid = hit.importUID { return allowedImportUIDs.contains(uid) }
            return false
        }

        func allows(_ line: ResolvedEvidenceLine) -> Bool {
            if isEverything { return true }
            if let id = line.conversationID, allowedConversationIDs?.contains(id) == true { return true }
            if let uid = line.importUID, allowedImportUIDs.contains(uid) { return true }
            return false
        }
    }

    fileprivate struct DayFilter {
        let year: Int?
        let month: Int
        let day: Int
        let timeZone: TimeZone

        func matches(_ milliseconds: Int64) -> Bool {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
            let found = calendar.dateComponents([.year, .month, .day], from: date)
            guard found.month == month, found.day == day else { return false }
            if let year { return found.year == year }
            return true
        }

        /// Local-day windows in the device time zone, for filtering candidates before LIMIT. A date without
        /// a year matches every year present in the transcript table (plus a crossing year), never a guess.
        func prefilterWindows(in db: Database) throws -> [KeywordSearch.Span] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            func dayWindow(_ year: Int) -> KeywordSearch.Span? {
                var components = DateComponents()
                components.year = year
                components.month = month
                components.day = day
                guard let raw = calendar.date(from: components) else { return nil }
                let found = calendar.dateComponents([.year, .month, .day], from: raw)
                guard found.year == year, found.month == month, found.day == day else { return nil }
                let startDate = calendar.startOfDay(for: raw)
                guard let next = calendar.date(byAdding: .day, value: 1, to: startDate) else { return nil }
                let start = Int64((startDate.timeIntervalSince1970 * 1000).rounded())
                let end = Int64((next.timeIntervalSince1970 * 1000).rounded())
                guard end > start else { return nil }
                return .init(start: start, end: end)
            }
            if let year {
                return [dayWindow(year)].compactMap { $0 }
            }
            let bounds = try Row.fetchOne(db, sql: """
                SELECT (SELECT start_time FROM transcript_chunk ORDER BY start_time LIMIT 1) AS lo,
                       (SELECT start_time FROM transcript_chunk ORDER BY start_time DESC LIMIT 1) AS hi
                """)
            guard let loSeconds: Double = bounds?["lo"], let hiSeconds: Double = bounds?["hi"] else { return [] }
            let loYear = calendar.component(.year, from: Date(timeIntervalSince1970: loSeconds))
            let hiYear = calendar.component(.year, from: Date(timeIntervalSince1970: hiSeconds)) + 1
            guard loYear <= hiYear else { return [] }
            let lastYear = min(hiYear, loYear + 500)
            var windows: [KeywordSearch.Span] = []
            for year in loYear...lastYear {
                if let window = dayWindow(year) { windows.append(window) }
            }
            return windows
        }
    }

    private static let monthNumbers: [String: Int] = [
        "january": 1, "jan": 1, "february": 2, "feb": 2, "march": 3, "mar": 3,
        "april": 4, "apr": 4, "may": 5, "june": 6, "jun": 6, "july": 7, "jul": 7,
        "august": 8, "aug": 8, "september": 9, "sept": 9, "sep": 9,
        "october": 10, "oct": 10, "november": 11, "nov": 11, "december": 12, "dec": 12
    ]

    static func dayFilter(in text: String, timeZone: TimeZone) -> DayFilter? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let regex = try? NSRegularExpression(pattern: "\\b(\\d{4})-(\\d{1,2})-(\\d{1,2})\\b") {
            let ns = trimmed as NSString
            if let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges == 4,
               let year = Int(ns.substring(with: match.range(at: 1))),
               let month = Int(ns.substring(with: match.range(at: 2))),
               let day = Int(ns.substring(with: match.range(at: 3))),
               validDay(year: year, month: month, day: day, timeZone: timeZone) {
                return DayFilter(year: year, month: month, day: day, timeZone: timeZone)
            }
        }
        let words = KeywordSearch.words(in: trimmed)
        for (index, word) in words.enumerated() {
            guard let month = monthNumbers[word.token] else { continue }
            func number(_ token: String) -> Int? {
                let digits = token.prefix { $0.isASCII && $0.isNumber }
                let suffix = token.drop(while: { $0.isASCII && $0.isNumber })
                guard !digits.isEmpty, suffix.isEmpty || ["st", "nd", "rd", "th"].contains(String(suffix)) else { return nil }
                return Int(String(digits))
            }
            var day: Int?
            var dayIndex: Int?
            if index + 1 < words.count, let next = number(words[index + 1].token), (1...31).contains(next) {
                day = next; dayIndex = index + 1
            } else if index > 0, let previous = number(words[index - 1].token), (1...31).contains(previous) {
                day = previous; dayIndex = index - 1
            }
            guard let day, let dayIndex else { continue }
            var year: Int?
            for candidate in [index + 2, index - 2, dayIndex + 1, dayIndex - 2, index + 1, index - 1]
                where words.indices.contains(candidate) {
                let token = words[candidate].token
                if token.count == 4, let value = Int(token), (1000...2999).contains(value) {
                    year = value
                    break
                }
            }
            guard validDay(year: year, month: month, day: day, timeZone: timeZone) else { continue }
            return DayFilter(year: year, month: month, day: day, timeZone: timeZone)
        }
        return nil
    }

    private static func validDay(year: Int?, month: Int, day: Int, timeZone: TimeZone) -> Bool {
        guard (1...12).contains(month), (1...31).contains(day) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = DateComponents()
        components.year = year ?? 2024
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return false }
        let found = calendar.dateComponents([.year, .month, .day], from: date)
        return found.month == month && found.day == day && (year == nil || found.year == year)
    }
}

fileprivate struct ResolvedEvidenceLine {
    let anchor: AskStore.Anchor
    let conversationID: Int64?
    let importUID: String?
    let speaker: String?
}

fileprivate struct ConversationMeta {
    let importID: Int64?
    let shown: Bool
    let timeKnown: Bool
    let timing: String?
}

fileprivate struct EvidenceLane {
    let importID: Int64?
    let importUID: String?
}

fileprivate final class EvidenceLookup {
    private let db: Database
    private let kept: AskKeptPrivate
    private let processing: ProcessingStore
    private var transcripts: [Int64: [ProcessingStore.TranscriptLine]] = [:]
    private var metas: [Int64: ConversationMeta] = [:]

    fileprivate init(database: RecapDatabase, db: Database, kept: AskKeptPrivate) {
        self.db = db
        self.kept = kept
        self.processing = ProcessingStore(database: database)
    }

    private func precheck(segment: Int64, start: Int64, end: Int64) throws -> EvidenceLane? {
        guard start <= end else { return nil }
        if try kept.covers(db, segment: segment, start: start, end: end) { return nil }
        let probeEnd = end > start ? end : (start == Int64.max ? start : start + 1)
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=? AND start_time<? AND end_time>?)
            """, arguments: [segment, probeEnd, start]) == true { return nil }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT s.import_id AS import_id,i.uid AS import_uid,i.state AS import_state,i.local_only AS import_local_only
            FROM segment s LEFT JOIN outside_import i ON i.id=s.import_id WHERE s.id=?
            """, arguments: [segment]) else { return nil }
        let importID: Int64? = row["import_id"]
        if importID != nil {
            guard let uid: String = row["import_uid"], (row["import_state"] as String?) == "ready",
                  (row["import_local_only"] as Int?) == 0 else { return nil }
            return EvidenceLane(importID: importID, importUID: uid)
        }
        return EvidenceLane(importID: nil, importUID: nil)
    }

    private func conversationMeta(_ id: Int64) throws -> ConversationMeta? {
        if let cached = metas[id] { return cached }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.id,c.ambient,c.import_id,i.time_known,i.timing
            FROM conversation c LEFT JOIN outside_import i ON i.id=c.import_id WHERE c.id=?
            """, arguments: [id]) else { return nil }
        let importID: Int64? = row["import_id"]
        let ambient: Int64 = row["ambient"]
        let timeKnown = (row["time_known"] as Int?) != 0
        let meta = ConversationMeta(importID: importID, shown: ambient == 0 || importID != nil,
                                    timeKnown: timeKnown, timing: row["timing"] as String?)
        metas[id] = meta
        return meta
    }

    private func transcript(_ conversationID: Int64) throws -> [ProcessingStore.TranscriptLine] {
        if let cached = transcripts[conversationID] { return cached }
        guard transcripts.count < evidenceMaxTranscriptReads else { return [] }
        let lines = try ConversationTranscript.read(db, conversationID: conversationID, store: processing)?.lines ?? []
        transcripts[conversationID] = lines
        return lines
    }

    private func importConversation(_ importID: Int64) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT id FROM conversation WHERE import_id=? AND state!='merged' ORDER BY id LIMIT 1
            """, arguments: [importID])
    }

    private func pendantOwner(start: Int64) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT id,end_time FROM conversation
            WHERE state!='merged' AND import_id IS NULL AND start_time<=?
            ORDER BY start_time DESC,end_time DESC,id LIMIT 1
            """, arguments: [start]) else { return nil }
        guard (row["end_time"] as Int64) >= start else { return nil }
        return row["id"]
    }

    private func rawLine(segment: Int64, start: Int64, end: Int64, quote: String?) throws -> AskStore.Anchor? {
        guard let text = try String.fetchOne(db, sql: """
            SELECT text FROM transcript_chunk
            WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)=?
              AND CAST(round(end_time*1000) AS INTEGER)=? ORDER BY id LIMIT 1
            """, arguments: [segment, start, end]) else { return nil }
        if let quote, quote != text { return nil }
        return AskStore.Anchor(segmentID: segment, startTime: start, endTime: end, quote: text)
    }

    private func matches(_ line: ProcessingStore.TranscriptLine, segment: Int64, start: Int64, end: Int64, quote: String?) -> Bool {
        line.segmentID == segment && line.startTime == start && line.endTime == end && (quote == nil || line.text == quote)
    }

    private func resolved(_ line: ProcessingStore.TranscriptLine, conversationID: Int64, lane: EvidenceLane) -> ResolvedEvidenceLine {
        ResolvedEvidenceLine(anchor: AskStore.Anchor(segmentID: line.segmentID, startTime: line.startTime,
                                                     endTime: line.endTime, quote: line.text),
                             conversationID: conversationID, importUID: lane.importUID, speaker: line.speaker)
    }

    fileprivate func resolveExact(segment: Int64, start: Int64, end: Int64, quote: String?) throws -> ResolvedEvidenceLine? {
        guard let lane = try precheck(segment: segment, start: start, end: end) else { return nil }
        if let importID = lane.importID {
            if let conversationID = try importConversation(importID) {
                guard let meta = try conversationMeta(conversationID), meta.shown else { return nil }
                if let line = try transcript(conversationID).first(where: { matches($0, segment: segment, start: start, end: end, quote: quote) }) {
                    return resolved(line, conversationID: conversationID, lane: lane)
                }
                return nil
            }
            guard let raw = try rawLine(segment: segment, start: start, end: end, quote: quote) else { return nil }
            return ResolvedEvidenceLine(anchor: raw, conversationID: nil, importUID: lane.importUID, speaker: nil)
        }
        if let owner = try pendantOwner(start: start) {
            guard let meta = try conversationMeta(owner), meta.shown else { return nil }
            if let line = try transcript(owner).first(where: { matches($0, segment: segment, start: start, end: end, quote: quote) }) {
                return resolved(line, conversationID: owner, lane: lane)
            }
            return nil
        }
        guard let raw = try rawLine(segment: segment, start: start, end: end, quote: quote) else { return nil }
        return ResolvedEvidenceLine(anchor: raw, conversationID: nil, importUID: nil, speaker: nil)
    }

    /// A search hit may name a chunk an owner's Separate cut into pieces. Return only the current whole
    /// pieces for that chunk; never slice text into a synthetic anchor.
    fileprivate func resolveHit(_ hit: KeywordSearch.Hit, queryTokens: Set<String>) throws -> [ResolvedEvidenceLine] {
        let raw = hit.anchor
        if let exact = try resolveExact(segment: raw.segmentID, start: raw.start, end: raw.end, quote: raw.quote) {
            return [exact]
        }
        guard let lane = try precheck(segment: raw.segmentID, start: raw.start, end: raw.end) else { return [] }
        guard lane.importID == nil else { return [] }
        if let owner = try pendantOwner(start: raw.start) {
            guard let meta = try conversationMeta(owner), meta.shown else { return [] }
        }
        guard let chunkID = try Int64.fetchOne(db, sql: """
            SELECT id FROM transcript_chunk
            WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)=?
              AND CAST(round(end_time*1000) AS INTEGER)=? AND text=? ORDER BY id LIMIT 1
            """, arguments: [raw.segmentID, raw.start, raw.end, raw.quote]) else { return [] }

        let ownerID = try pendantOwner(start: raw.start)
        var conversationIDs: [Int64] = ownerID.map { [$0] } ?? []
        let rows = try Row.fetchAll(db, sql: """
            SELECT c.id FROM conversation c
            WHERE c.state!='merged' AND c.import_id IS NULL AND \(ConversationOperations.shownSQL)
              AND c.start_time>? AND c.start_time<? ORDER BY c.start_time,c.id LIMIT 4
            """, arguments: [raw.start, raw.end])
        for row in rows {
            let id: Int64 = row["id"]
            if !conversationIDs.contains(id) { conversationIDs.append(id) }
        }
        var pieces: [(line: ProcessingStore.TranscriptLine, conversationID: Int64)] = []
        for id in conversationIDs {
            guard let meta = try conversationMeta(id), meta.shown else { continue }
            for line in try transcript(id) where line.chunkID == chunkID {
                pieces.append((line, id))
            }
        }
        guard !pieces.isEmpty else { return [] }
        let matching = pieces.filter { line in
            !Set(KeywordSearch.words(in: line.line.text).map(\.token)).isDisjoint(with: queryTokens)
        }
        let chosen = matching.isEmpty ? pieces : matching
        var seen = Set<String>()
        var result: [ResolvedEvidenceLine] = []
        let orderedPieces = chosen.sorted { lhs, rhs in
            let a = lhs.line, b = rhs.line
            if a.startTime != b.startTime { return a.startTime < b.startTime }
            if a.endTime != b.endTime { return a.endTime < b.endTime }
            if a.segmentID != b.segmentID { return a.segmentID < b.segmentID }
            if a.text != b.text { return a.text < b.text }
            return lhs.conversationID < rhs.conversationID
        }
        for piece in orderedPieces {
            let key = "\(piece.conversationID)-\(piece.line.segmentID)-\(piece.line.startTime)-\(piece.line.endTime)-\(piece.line.text)"
            guard seen.insert(key).inserted else { continue }
            // Each piece must still be an exact live line, in its own conversation and not covered by
            // Keep Private or a forgotten range; the parent chunk check above stays fail-safe.
            guard let verified = try resolveExact(segment: piece.line.segmentID, start: piece.line.startTime,
                                                  end: piece.line.endTime, quote: piece.line.text),
                  verified.conversationID == piece.conversationID else { continue }
            result.append(verified)
        }
        return result
    }

    fileprivate func label(for line: ResolvedEvidenceLine, timeZone: TimeZone) throws -> String {
        let meta: ConversationMeta?
        if let id = line.conversationID { meta = try conversationMeta(id) } else { meta = nil }
        let isImport = meta?.importID != nil || line.importUID != nil
        var parts: [String] = []
        if isImport { parts.append("Imported") }
        if let meta, meta.importID != nil, !meta.timeKnown {
            parts.append("Time unknown")
        } else if let meta, meta.importID != nil, meta.timing == "estimated" {
            parts.append("Estimated time")
        } else {
            parts.append(dateText(line.anchor.startTime, timeZone: timeZone))
        }
        if let speaker = line.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            parts.append(speaker)
        }
        return parts.joined(separator: " · ")
    }

    private func dateText(_ milliseconds: Int64, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }
}
