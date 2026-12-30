import Foundation
import GRDB

/// PRF1 slice 5: people and pet profiles in the mirror, one document per person or pet (`PUT /v1/mirror/people/{id}`).
///
/// The owner's own details (typed, or a correction) are the owner's data and always go. A learned detail goes only while
/// at least one sentence it came from is in a conversation the mirror carries (`MirrorDocument.readAll` decides that
/// with the conversation rules: deleted, forgotten and kept-private conversations are never there), so deleting,
/// forgetting or keeping private the last such conversation withdraws it on the next upload. Every detail lists only
/// those sources, and first and last seen come from them. A value the owner corrected lists the sentences behind the
/// value it replaced as `earlier_sources`, never as its proof.
/// The projection only reads profiles; recaps and their documents never change because of one.
enum MirrorProfiles {
    /// The document contract the server checks (`server/recap_server/mirror_profiles.py`).
    static let version = 1
    /// Most sources a detail lists, newest first; shared with the server's `MAX_SOURCES`. First and last seen still
    /// come from every eligible source.
    static let maxSources = 200

    /// A conversation in the mirror: its start, and each transcript line's mirror `idx` by the line key profile
    /// sources use (`segmentUID@startTime`).
    struct Conversation: Equatable {
        var start: Int64
        var lines: [String: Int]

        static func lineKey(_ line: ProcessingStore.TranscriptLine) -> String { "\(line.segmentUID)@\(line.startTime)" }
    }

    /// The documents by person id: every person or pet with an owner detail or an eligible learned detail, and every pet named in a mirrored
    /// conversation (so the connector knows it is a pet). `people` holds the person ids the conversation documents name.
    static func read(_ db: Database, conversations: [Int64: Conversation], people: Set<Int64>) throws -> [String: Data] {
        var sources: [Int64: [[String: Any]]] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT fact_id,conversation_id,start_time,line_key,sentence,speaker_label FROM profile_fact_evidence
            ORDER BY COALESCE(start_time,0) DESC,id DESC
            """) {
            let conversationID: Int64 = row["conversation_id"]
            guard let conversation = conversations[conversationID] else { continue }
            let start: Int64? = row["start_time"], key: String = row["line_key"], speaker: String? = row["speaker_label"]
            let source: [String: Any] = [
                "conversation_id": String(conversationID),
                "idx": conversation.lines[key].map { $0 as Any } ?? NSNull(),
                "start_ms": start.map { max(0, $0 - conversation.start) as Any } ?? NSNull(),
                "said_at": start ?? conversation.start,
                "quote": row["sentence"] as String,
                "speaker": speaker.map { $0 as Any } ?? NSNull()
            ]
            let factID: Int64 = row["fact_id"]
            sources[factID, default: []].append(source)
        }
        let facts = try Row.fetchAll(db, sql: """
            SELECT id,person_id,field,display_value,unit,author,observed_on,updated_at,superseded_at,superseded_by FROM profile_fact
            ORDER BY field,COALESCE(last_seen,updated_at) DESC,id
            """)
        // A corrected value's history: the details it replaced, and the ones they replaced.
        var replaced: [Int64: [Int64]] = [:]
        for fact in facts {
            let id: Int64 = fact["id"]
            if let next: Int64 = fact["superseded_by"] { replaced[next, default: []].append(id) }
        }
        func earlier(_ id: Int64) -> [[String: Any]] {
            var result: [[String: Any]] = [], pending = replaced[id] ?? [], seen: Set<Int64> = [id]
            while let next = pending.popLast() {
                guard seen.insert(next).inserted else { continue }
                result += sources[next] ?? []
                pending += replaced[next] ?? []
            }
            // Newest first across every replaced value, within the cap.
            let sorted = result.enumerated().sorted { a, b in
                let x = a.element["said_at"] as? Int64 ?? 0, y = b.element["said_at"] as? Int64 ?? 0
                return x != y ? x > y : a.offset < b.offset
            }
            return Array(sorted.prefix(maxSources).map(\.element))
        }
        var byPerson: [Int64: [[String: Any]]] = [:]
        for fact in facts where (fact["superseded_at"] as Int64?) == nil {
            let id: Int64 = fact["id"], person: Int64 = fact["person_id"]
            let own = sources[id] ?? [], before = earlier(id)
            guard (fact["author"] as String) == ProfileStore.Author.owner.rawValue || !own.isEmpty else { continue }
            let times = own.compactMap { $0["said_at"] as? Int64 }
            let unit: String? = fact["unit"], observed: String? = fact["observed_on"]
            byPerson[person, default: []].append([
                "id": String(id), "field": fact["field"] as String, "value": fact["display_value"] as String,
                "unit": unit.map { $0 as Any } ?? NSNull(), "author": fact["author"] as String,
                "observed_on": observed.map { $0 as Any } ?? NSNull(),
                "first_seen": times.min().map { $0 as Any } ?? NSNull(), "last_seen": times.max().map { $0 as Any } ?? NSNull(),
                "revision": fact["updated_at"] as Int64, "sources": Array(own.prefix(maxSources)), "earlier_sources": before
            ])
        }
        var documents: [String: Data] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,name,aliases,kind FROM person ORDER BY id") {
            let id: Int64 = row["id"], kind: String = row["kind"]
            let details = byPerson[id] ?? []
            guard !details.isEmpty || (kind == ProfileStore.Kind.pet.rawValue && people.contains(id)) else { continue }
            let aliases = (row["aliases"] as String).data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String] ?? []
            documents[String(id)] = try JSONSerialization.data(withJSONObject: [
                "version": version, "name": row["name"] as String, "aliases": aliases, "kind": kind, "facts": details
            ], options: [.sortedKeys])
        }
        return documents
    }
}
