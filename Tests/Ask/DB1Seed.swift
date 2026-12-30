import XCTest
import GRDB
@testable import Recap

enum DB1Random {
    struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func gaussian() -> Double {
            let u = max(uniform(), 1e-12), v = uniform()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }
}

enum DB1Seed {
    static let conversations = 1_000, turnsPerConversation = 100, voices = 300, people = 20
    static let hour: Int64 = 3_600_000
    @discardableResult
    static func seed(_ f: AskPeopleActionsTests.Fixture) throws -> (people: [Int64], conversations: [Int64]) {
        var random = DB1Random.SplitMix(seed: 0x5BC9)
        func unit(_ v: [Float]) -> [Float] { let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot(); return v.map { $0 / n } }
        let library = (0..<Self.voices).map { _ in unit((0..<256).map { _ in Float(random.gaussian()) }) }
        return try f.db.queue.write { db in
            var people: [Int64] = []
            for p in 0..<Self.people {
                try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: ["Person \(p)"])
                let person = db.lastInsertedRowID; people.append(person)
                try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,?,?)", arguments: [person, t0, t0])
                let profile = db.lastInsertedRowID
                for _ in 0..<20 {
                    let vector = unit(zip(library[p], (0..<256).map { _ in Float(random.gaussian()) * 0.02 }).map(+))
                    try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,NULL,'tagged',?,10,?)",
                                   arguments: [profile, VoiceMath.encode(vector), t0])
                }
            }
            let turn = try db.makeStatement(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,confidence,voice_cluster)
                VALUES(?,?,?,?,?,?,?,?,?,?,?)
                """)
            var conversations: [Int64] = []
            for c in 0..<Self.conversations {
                let start = t0 + 2 * 86_400_000 + Int64(c) * hour
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(?,?)", arguments: [start, "v/\(start)-spkp1.opuslog"])
                let segment = db.lastInsertedRowID
                let speakers = [c % Self.voices, (c * 7 + 1) % Self.voices, (c * 13 + 2) % Self.voices]
                for index in 0..<Self.turnsPerConversation {
                    let begin = start + Int64(index) * 6_000, batch = start + Int64(index / 10) * 60_000, which = index % 3
                    let voice = speakers[which]
                    let vector = unit(zip(library[voice], (0..<256).map { _ in Float(random.gaussian()) * 0.05 }).map(+))
                    let known = voice < Self.people
                    try turn.execute(arguments: [segment, begin, begin + 6_000, batch, "S\(which + 1)", VoiceMath.encode(vector), -20,
                                                 known ? people[voice] : nil, known ? "auto" : "none", known ? 0.9 : nil, 1_000 + voice])
                }
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-12','closed')",
                               arguments: [start, start + Int64(Self.turnsPerConversation) * 6_000])
                conversations.append(db.lastInsertedRowID)
            }
            return (people, conversations)
        }
    }
}
