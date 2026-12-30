import Foundation
import GRDB

/// The mirror ranks existing transcript lines. The phone checks that each candidate still points to a current source.
struct AskSemanticSearch {
    struct Access: Equatable {
        let session: AccountSession
        let consentGeneration: Int
    }

    struct Filters {
        let kinds: [String]
        let from: Date?
        let until: Date?

        init?(arguments: [String: Any], timeZone: TimeZone) {
            guard let kinds = arguments["kinds"] as? [String],
                  kinds.isEmpty || kinds.contains("transcript") || kinds.contains("import"),
                  let from = arguments["from"] as? String, let to = arguments["to"] as? String,
                  let page = arguments["page"] as? String, page.isEmpty, arguments["query"] is String,
                  arguments.count == 5 else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let format = DateFormatter()
            format.calendar = calendar
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = timeZone
            format.dateFormat = "yyyy-MM-dd"
            func day(_ text: String) -> Date? {
                guard let parsed = format.date(from: text), format.string(from: parsed) == text else { return nil }
                return parsed
            }
            let first = day(from)
            let last = day(to)
            guard from.isEmpty || first != nil, to.isEmpty || last != nil,
                  (first ?? .distantPast) <= (last ?? .distantFuture) else { return nil }
            self.kinds = kinds
            self.from = first
            self.until = last.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) }
        }
    }

    struct Passage: Decodable {
        let conversationID: String
        let startedAt: Int64
        let startIndex: Int
        let endIndex: Int
        let start: Int64
        let end: Int64
        let text: String

        enum CodingKeys: String, CodingKey {
            case conversationID = "conversation_id", startedAt = "started_at", startIndex = "start_idx"
            case endIndex = "end_idx", start = "start_ms", end = "end_ms", text
        }
    }

    struct Match {
        let conversationID: Int64
        let importUID: String?
        let anchor: AskStore.Anchor
        let speaker: String?
        let text: String
    }

    struct Results {
        let passages: [Passage]
        let filters: Filters
        let accountID: String
        let partial: Bool
    }

    private struct Request: Encodable {
        let query: String
        let from: String?
        let to: String?
        let person: String?
        let topic: String?
        let conversationID: String?
        let limit: Int

        enum CodingKeys: String, CodingKey {
            case query, from, to, person, topic, conversationID = "conversation_id", limit
        }
    }

    private struct Response: Decodable {
        let status: String
        let passages: [Passage]
    }

    struct Search {
        let client: AskSemanticSearch
        let question: String
        let scope: AskStore.Scope
        let permitsNetwork: @Sendable () -> Bool

        func results(database: RecapDatabase, filters: Filters) async -> Results? {
            let query = question.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, query.unicodeScalars.count <= 512, permitsNetwork(),
                  let access = await client.access() else { return nil }
            do {
                let body = try await database.queue.read { db in
                    try request(db, query: query, filters: filters, accountID: access.session.accountID)
                }
                guard let body, permitsNetwork(), await client.access() == access, !Task.isCancelled else { return nil }
                guard let response = try await client.response(body, token: access.session.token),
                      permitsNetwork(), await client.access() == access, !Task.isCancelled else { return nil }
                return Results(passages: response.passages, filters: filters, accountID: access.session.accountID, partial: response.status == "partial")
            } catch {
                // Older servers, unavailable indexes, lost connectivity and invalid responses leave local search usable.
                return nil
            }
        }

        private func request(_ db: Database, query: String, filters: Filters, accountID: String) throws -> Request? {
            guard try String.fetchOne(db, sql: "SELECT account_id FROM profile WHERE id=1") == accountID,
                  try scopeAllowsSearch(db) else { return nil }
            var conversationID: String?
            var person: String?
            var topic: String?
            switch scope {
            case .everything: break
            case .conversation(let start, let end):
                let ids = try Int64.fetchAll(db, sql: """
                    SELECT c.id FROM conversation c WHERE c.start_time=? AND c.end_time=?
                      AND c.state!='merged' AND \(ConversationOperations.shownSQL) LIMIT 2
                    """, arguments: [start, end])
                guard ids.count == 1, let id = ids.first else { return nil }
                conversationID = String(id)
            case .person(let id): person = String(id)
            case .topic(let id): topic = String(id)
            }
            return Request(query: query, from: filters.from?.formatted(.iso8601), to: filters.until?.formatted(.iso8601),
                           person: person, topic: topic, conversationID: conversationID, limit: AskSemanticSearch.limit)
        }

        /// Suppress the request itself when the question starts from kept-private material.
        private func scopeAllowsSearch(_ db: Database) throws -> Bool {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            guard try !RuleProcessingIntervals.policy(db, start: now, end: now).isKeptPrivate else { return false }
            if case .everything = scope { return true }
            let (predicate, arguments) = scopePredicate
            return try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM conversation c WHERE c.state!='merged'
                  AND (\(predicate)) AND \(RuleProcessingIntervals.privateConversationSQL))
                """, arguments: arguments) == true
        }

        private var scopePredicate: (String, StatementArguments) {
            switch scope {
            case .everything: return ("1", [])
            case .conversation(let start, let end): return ("c.start_time=? AND c.end_time=?", [start, end])
            case .person(let id):
                return ("""
                    EXISTS(SELECT 1 FROM conversation_person WHERE conversation_id=c.id AND person_id=?)
                    OR EXISTS(SELECT 1 FROM item WHERE conversation_id=c.id AND person_id=? AND owner_state!='dropped' AND dup_of IS NULL)
                    """, [id, id])
            case .topic(let id):
                return ("""
                    EXISTS(SELECT 1 FROM conversation_thread WHERE conversation_id=c.id AND thread_id=?)
                    OR EXISTS(SELECT 1 FROM item WHERE conversation_id=c.id AND thread_id=? AND owner_state!='dropped' AND dup_of IS NULL)
                    """, [id, id])
            }
        }

        func matches(_ db: Database, store: ProcessingStore, results: Results) throws -> [Match] {
            guard !results.passages.isEmpty, try scopeAllowsSearch(db),
                  try String.fetchOne(db, sql: "SELECT account_id FROM profile WHERE id=1") == results.accountID else { return [] }
            let (predicate, arguments) = scopePredicate
            var transcripts: [Int64: ConversationTranscript.Transcript] = [:]
            var matches: [Match] = []
            for passage in results.passages {
                guard let id = Int64(passage.conversationID), passage.startIndex == passage.endIndex,
                      try Bool.fetchOne(db, sql: """
                          SELECT 1 FROM conversation c WHERE c.id=? AND c.start_time=? AND c.state!='merged'
                            AND \(ConversationOperations.shownSQL) AND NOT \(RuleProcessingIntervals.privateConversationSQL)
                            AND (\(predicate))
                          """, arguments: [id, passage.startedAt] + arguments) == true,
                      try MirrorDocument.shareable(db, conversationID: id),
                      let transcript = try (transcripts[id] ?? ConversationTranscript.read(db, conversationID: id, store: store)),
                      transcript.lines.indices.contains(passage.startIndex) else { continue }
                transcripts[id] = transcript
                let line = transcript.lines[passage.startIndex]
                guard let match = try match(db, passage: passage, id: id, line: line, importID: transcript.importID, filters: results.filters) else { continue }
                matches.append(match)
            }
            return matches
        }

        private func match(_ db: Database, passage: Passage, id: Int64, line: ProcessingStore.TranscriptLine,
                           importID: Int64?, filters: Filters) throws -> Match? {
            let kind = importID == nil ? "transcript" : "import"
            let local = MirrorDocument.speakerAndText(line)
            let offsets = MirrorDocument.offsets(of: line, from: passage.startedAt)
            let date = Date(timeIntervalSince1970: Double(line.startTime) / 1000)
            guard filters.kinds.isEmpty || filters.kinds.contains(kind),
                  date >= (filters.from ?? .distantPast), date < (filters.until ?? .distantFuture),
                  line.startTime < line.endTime, offsets.start < offsets.end,
                  offsets.start == passage.start, offsets.end == passage.end,
                  local.text.utf8.elementsEqual(passage.text.utf8),
                  try !RuleProcessingIntervals.policy(db, start: line.startTime, end: line.endTime).isKeptPrivate,
                  try Bool.fetchOne(db, sql: """
                      SELECT 1 FROM segment s WHERE s.id=? AND s.kind='audio'
                        AND (s.audio_path IS NOT NULL OR s.local_state='archived')
                        AND NOT EXISTS(SELECT 1 FROM forgotten_range WHERE segment_id=s.id AND start_time<? AND end_time>?)
                      """, arguments: [line.segmentID, line.endTime, line.startTime]) == true else { return nil }
            let importUID = try importID.flatMap { try String.fetchOne(db, sql: "SELECT uid FROM outside_import WHERE id=?", arguments: [$0]) }
            let anchor = AskStore.Anchor(segmentID: line.segmentID, startTime: line.startTime, endTime: line.endTime, quote: line.text)
            return Match(conversationID: id, importUID: importUID, anchor: anchor, speaker: local.speaker, text: local.text)
        }
    }

    private static let limit = 8
    /// Nil: the account's server, read per request (it can be chosen on the sign-in page after this was made).
    var baseURL: URL? = nil
    var http: any AccountHTTPTransport = AccountURLSession(timeout: 2)
    let access: @MainActor @Sendable () -> Access?

    private func response(_ body: Request, token: String) async throws -> Response? {
        var request = URLRequest(url: (baseURL ?? AccountConfiguration.serverURL).appendingPathComponent("v1/mirror/search/semantic"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        guard let size = request.httpBody?.count, size <= 4_096 else { return nil }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await http.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 96_000 else { return nil }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        guard decoded.status == "ok" || decoded.status == "partial", decoded.passages.count <= Self.limit else { return nil }
        return decoded
    }
}
