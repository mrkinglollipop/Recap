import Foundation
import GRDB

/// VOICE3: how the Unknown Voices page sorts its backlog, so one tap answers a whole group.
///
/// - `media`: voices that sound like TV, music or a room in the background. A voice qualifies when its centroid is
///   at least `clusterThreshold` (0.5) from something the owner already marked TV or background, or when it is much
///   quieter than the pendant wearer (`quietGap` dB under the owner's own median turn) and sounds like no known person
///   (under 0.5 to every person profile). It is a suggestion: the owner reviews it and keeps any real person.
/// - `similar`: voices close enough to read as one (`similarThreshold`, between naming's 0.6 and joining's 0.7),
///   keyed by the most-heard voice of each set. Naming the row names each voice, through the usual tag.
/// - `sorted`: voices the owner has answered (named, or marked not a person), for the progress bar.
struct VoiceBacklog: Equatable {
    var media: Set<Int64> = []
    var similar: [Int64: [Int64]] = [:]
    var sorted = 0
    static let similarThreshold: Float = 0.62
    static let quietGap: Double = 15
    /// Library voices the owner kept as a real person from the TV group (✕), by cluster. They are never suggested as TV
    /// again and stay unnamed, so they can be named now or later.
    static let keptKey = "voice3.keptAsPerson"
}

extension SpeakerStore {
    func keptAsPerson(_ db: Database) throws -> Set<Int64> {
        guard let json = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key=?", arguments: [VoiceBacklog.keptKey]),
              let ids = try? JSONDecoder().decode([Int64].self, from: Data(json.utf8)) else { return [] }
        return Set(ids)
    }
    /// ✕ on the TV group's review keeps the voice as a person (and the arrow puts it back). Nothing else changes:
    /// the voice stays unnamed, with its clips and clusters.
    func keepAsPerson(clusters: Set<Int64>, kept: Bool) throws {
        try database.queue.write { db in
            var ids = try keptAsPerson(db)
            if kept { ids.formUnion(clusters) } else { ids.subtract(clusters) }
            let json = String(decoding: try JSONEncoder().encode(ids.sorted()), as: UTF8.self)
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [VoiceBacklog.keptKey, json])
        }
    }
}

extension SpeakerStore {
    func voiceBacklog(groups: [VoiceGroup]) throws -> VoiceBacklog {
        try database.queue.read { db in
            var result = VoiceBacklog()
            result.sorted = try Int.fetchOne(db, sql: """
                SELECT COUNT(DISTINCT voice_cluster) FROM speaker_turn WHERE voice_cluster IS NOT NULL
                AND ((person_id IS NOT NULL AND assignment='owner') OR suppressed_profile_id IS NOT NULL)
                """) ?? 0
            guard !groups.isEmpty else { return result }
            let ids = groups.map(\.id)
            var members: [Int64: [Turn]] = [:]
            for start in stride(from: 0, to: ids.count, by: 400) {
                let slice = Array(ids[start..<min(start + 400, ids.count)])
                for turn in try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE person_id IS NULL AND mixed_clip=0 AND voice_cluster IN (\(slice.map { _ in "?" }.joined(separator: ",")))",
                                            arguments: StatementArguments(slice)).map(Turn.init(row:)) {
                    members[turn.cluster!, default: []].append(turn)
                }
            }
            let centroids = members.compactMapValues { Self.centroid($0) }
            let profiles = try profiles(db)
            let dispositions = try dispositionProfiles(db)
            let background = profiles.filter { profile in
                profile.personID == nil && [NonPersonReason.media, .background].contains(dispositions[profile.id]?.reason)
            }.compactMap(\.centroid)
            let people = profiles.filter { $0.personID != nil }.compactMap(\.centroid)
            let ownerLoudness = try Double.fetchAll(db, sql: """
                SELECT t.loudness FROM speaker_turn t JOIN person p ON p.id=t.person_id
                WHERE p.is_self=1 AND t.assignment='owner' AND t.loudness>-100 ORDER BY t.id DESC LIMIT 200
                """).sorted()
            let ownerMedian = ownerLoudness.isEmpty ? nil : ownerLoudness[ownerLoudness.count / 2]
            let kept = try keptAsPerson(db)
            for id in ids where !kept.contains(id) {
                guard let centroid = centroids[id], let turns = members[id] else { continue }
                if background.contains(where: { VoiceMath.cosine(centroid, $0) >= tuning.clusterThreshold }) { result.media.insert(id); continue }
                let seconds = turns.reduce(0) { $0 + $1.seconds }
                let loudness = turns.reduce(0) { $0 + $1.loudness * $1.seconds } / max(seconds, 0.001)
                if let ownerMedian, loudness <= ownerMedian - VoiceBacklog.quietGap,
                   !people.contains(where: { VoiceMath.cosine(centroid, $0) >= tuning.clusterThreshold }) {
                    result.media.insert(id)
                }
            }
            // Similar voices, most heard first: each voice joins the first earlier leader it is close to.
            var leaders: [(id: Int64, centroid: [Float])] = []
            for id in ids where !result.media.contains(id) {
                guard let centroid = centroids[id] else { continue }
                if let leader = leaders.first(where: { VoiceMath.cosine(centroid, $0.centroid) >= VoiceBacklog.similarThreshold }) {
                    result.similar[leader.id, default: [leader.id]].append(id)
                } else {
                    leaders.append((id, centroid))
                }
            }
            return result
        }
    }
}
