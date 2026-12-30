#if DEBUG
import Foundation
import GRDB

/// Explicit, disposable simulator library. All screens use their production views and stores.
/// No audio files, capture runtime, provider or owner database is used.
@MainActor enum PerformanceLibrary {
    static var requested: Bool { AskPreview.scenario == "perf1" }
    static let shared = try! Library()

    final class Library {
        let database: RecapDatabase
        let conversations: [RecapConversation]
        init() throws {
            let database = try RecapDatabase(path: ":memory:")
            self.database = database
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: Date())
            var cards: [RecapConversation] = []
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','perf1',1,'apple_fm','fixture',1,1,'device',1)")
                for id in 2...151 {
                    try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(?,?,1)", arguments: [id, String(format: "Person %03d", id - 1)])
                }
                for id in 1...300 {
                    try db.execute(sql: "INSERT INTO thread(id,title,owner_named,pinned) VALUES(?,?,1,?)", arguments: [id, String(format: "Topic %03d", id), id <= 5])
                }
                for index in 0..<400 {
                    let id = Int64(index + 1)
                    let day = calendar.date(byAdding: .day, value: -(index % 60), to: today)!
                    // First three cards are the long recordings, on separate days.
                    let start = Int64(day.timeIntervalSince1970 * 1000) + Int64(index < 3 ? 20 * 3_600_000 : 8 * 3_600_000 + (index / 60) * 2_000_000)
                    let duration = index < 3 ? Int64(10_800_000 + index * 1_800_000) : 600_000
                    let title = String(format: "Library recap %03d", index + 1)
                    let gist = "Person 001 and Person 002 reviewed the plan with Person 003. Next steps involve Person 004 and Person 005."
                    try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,?,'closed')", arguments: [id, start, start + duration, day.formatted(.iso8601.year().month().day().dateSeparator(.dash))])
                    try db.execute(sql: "INSERT INTO segment(id,uid,start_time) VALUES(?,?,?)", arguments: [id, "perf1-segment-\(id)", Double(start) / 1000])
                    var lines: [TranscriptChunk] = []
                    let count = Int(duration / 10_000)
                    for line in 0..<count {
                        let at = Double(start + Int64(line * 10_000)) / 1000
                        let text = "Person \(String(format: "%03d", line % 12 + 1)): We reviewed item \(line + 1), the schedule, the materials and the next steps for this project."
                        try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [id, at, at + 10, text])
                        lines.append(TranscriptChunk(id: db.lastInsertedRowID, segmentID: id, start: at, end: at + 10, text: text, audioPath: ""))
                    }
                    let sections: [[String: String]] = (0..<36).map { point in
                        ["heading": "Planning \(point + 1)", "body": "Person 001 and Person 002 agreed on item \(point + 1). Person 003 will coordinate with Person 004, Person 005 and Person 006. This includes the timeline, costs and follow-up discussion."]
                    }
                    let body = String(decoding: try JSONSerialization.data(withJSONObject: ["title": title, "gist": gist, "summary_sections": sections]), as: UTF8.self)
                    try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,1)", arguments: [String(id), body])
                    for person in Set([2] + (0..<12).map { (index * 7 + $0) % 149 + 3 }) {
                        try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [id, person])
                    }
                    for topic in Set([index % 300 + 1, (index + 113) % 300 + 1]) {
                        try db.execute(sql: "INSERT INTO conversation_thread VALUES(?,?,1)", arguments: [id, topic])
                    }
                    cards.append(RecapConversation(id: "perf1-\(id)", startMilliseconds: start, endMilliseconds: start + duration, lines: lines, conversationID: id, aiTitle: title, aiGist: gist))
                }
                let asks = AskStore(database: database)
                for index in 0..<80 {
                    let exchange = try asks.beginExchange(db, threadID: nil, question: "Library question \(index + 1)", scope: .everything, scopeLabel: "")
                    try asks.finishExchange(db, exchangeID: exchange.exchangeID, exchangeUID: exchange.exchangeUID, answer: "Person 001 and Person 002 reviewed the schedule.", sources: [], engine: "device")
                }
            }
            conversations = cards.sorted { $0.start > $1.start }
            let settings = try AccountSettings(database: database)
            settings.set(true, forKey: "processing.onDeviceOnly")
        }
        @MainActor func coordinator() -> AskCoordinator {
            AskCoordinator(database: database, service: nil,
                           choices: AskModelSettings(defaults: try! AccountSettings(database: database), keys: AskPreview.Keys()), phoneActions: AskPreview.PhoneActions())
        }
    }
}
#endif
