#if DEBUG
import Foundation
import GRDB

/// `-F5AskScenario pt1a`: the People and Topics boards' names, in the in-memory preview database (no owner data).
enum PeopleSample {
    /// Footnote voices tour (`-F5AskScenario fn1`): one person named in Footnote but not yet in a conversation,
    /// with one voice link, so People shows "Named in Footnote" and the swipe offers Merge.
    static let footnotePersonID: Int64 = 40
    static func seedFootnote(_ db: Database) throws {
        try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(?,'Sam',1)", arguments: [footnotePersonID])
        try db.execute(sql: "INSERT INTO footnote_link(voice_id,person_id,added_at) VALUES('fv_000000000000000000000001',?,0)",
                       arguments: [footnotePersonID])
    }
    /// MRG1 proof: the extraction duplicate has six conversations; the owner's voice has one.
    static func seedMerge(_ db: Database) throws {
        try seed(db)
        try db.execute(sql: """
            UPDATE person SET name='Kai DeMarco',owner_named=1 WHERE id=2;
            UPDATE person SET name='Ky Demarko' WHERE id=3;
            UPDATE conversation_person SET person_id=3 WHERE person_id=2 AND conversation_id<>1;
            INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(2,1,1);
            INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence)
              SELECT 1,start_time,start_time+5000,start_time,'S1',2,'owner',1 FROM conversation WHERE id=1;
            """)
        var vector = [Float](repeating: 0, count: 256); vector[0] = 1
        try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) SELECT v.id,t.id,'tagged',?,1,1 FROM voice_profile v JOIN speaker_turn t ON t.person_id=v.person_id WHERE v.person_id=2", arguments: [VoiceMath.encode(vector)])
    }

    /// PRF1 screen tour (`-F5AskScenario prf1`): Jordan, a person with details learned from conversations (each with
    /// its sentence) and typed by the owner, and three voice-tagged clips so Profile type warns that they will clear;
    /// Biscuit, a dog with pet details and no voice; Theo Marsh, a well-known neighbour with a likely duplicate.
    /// Fictional names on top of `seed`.
    static func seedProfiles(_ db: Database) throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        func start(daysAgo: Int, hour: Int) -> Int64 {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: today)!
            return Int64(calendar.date(bySettingHour: hour, minute: 5, second: 0, of: day)!.timeIntervalSince1970 * 1000)
        }
        func dayKey(_ daysAgo: Int) -> String {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: calendar.date(byAdding: .day, value: -daysAgo, to: today)!)
        }
        /// `gist` defaults to the title, which the rows hide as a repeat; give one to show a real gist line.
        func conversation(_ title: String, gist: String? = nil, daysAgo: Int, hour: Int) throws -> (id: Int64, start: Int64) {
            let begin = start(daysAgo: daysAgo, hour: hour)
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,?,'closed')",
                           arguments: [begin, begin + 1_500_000, dayKey(daysAgo)])
            let id = db.lastInsertedRowID
            let body = "{\"title\":\"\(title)\",\"gist\":\"\(gist ?? title + ".")\"}"
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,1)", arguments: [String(id), body])
            return (id, begin)
        }
        func person(_ name: String, kind: String) throws -> Int64 {
            try db.execute(sql: "INSERT INTO person(name,owner_named,kind) VALUES(?,1,?)", arguments: [name, kind])
            return db.lastInsertedRowID
        }
        func link(_ conversationID: Int64, _ personID: Int64) throws {
            try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [conversationID, personID])
        }
        /// One detail; a learned one gets its sentences, said `offset` seconds into each conversation.
        func fact(_ personID: Int64, _ field: String, _ value: String, owner: Bool = false, observedOn: String? = nil, precision: String? = nil,
                  sources: [(conversation: (id: Int64, start: Int64), offset: Int64, sentence: String, speaker: String)] = []) throws {
            let lines: [Int64] = sources.map { $0.conversation.start + $0.offset * 1000 }
            let firstSeen: Int64? = lines.min(), lastSeen: Int64? = lines.max()
            let typed: Int64 = start(daysAgo: 3, hour: 9)
            let created: Int64 = firstSeen ?? typed, updated: Int64 = lastSeen ?? typed
            let author: String = owner ? "owner" : "learned"
            try db.execute(sql: """
                INSERT INTO profile_fact(person_id,field,display_value,normalized_value,author,observed_on,observed_precision,first_seen,last_seen,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [personID, field, value, ProfileStore.normalize(value), author, observedOn, precision, firstSeen, lastSeen, created, updated])
            let factID = db.lastInsertedRowID
            for (source, line) in zip(sources, lines) {
                try db.execute(sql: """
                    INSERT INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,start_time,end_time,line_key,sentence,speaker_label,created_at)
                    VALUES(?,?,0,?,?,?,?,?,?)
                    """, arguments: [factID, source.conversation.id, line, line + 6000, "prf1-\(source.conversation.id)-\(line)", source.sentence, source.speaker, line])
            }
        }

        let lunch = try conversation("Lunch with Jordan", daysAgo: 1, hour: 12)
        let pickup = try conversation("School pickup plans", daysAgo: 4, hour: 15)
        let vet = try conversation("Biscuit’s checkup", daysAgo: 2, hour: 10)
        let jordan = try person("Jordan", kind: "person")
        for id in [lunch.id, pickup.id] { try link(id, jordan) }
        try fact(jordan, "relationship", "Friend from college", owner: true)
        try fact(jordan, "employer", "Northwind Labs", sources: [
            (lunch, 252, "I just started at Northwind Labs, on the data team.", "Jordan"),
            (pickup, 95, "Jordan can’t drive Thursday, Northwind has an offsite.", "You")])
        try fact(jordan, "kids", "Maya and Ellie", sources: [(lunch, 610, "Maya starts kindergarten next fall, and Ellie just turned two.", "Jordan")])
        try fact(jordan, "birthday", "March 14", owner: true, observedOn: "--03-14", precision: "month_day")
        // Three clips the owner tagged as Jordan (as SpeakerStore's tag does): Mark as Pet would clear them.
        for offset in [20, 260, 615] as [Int64] {
            let begin = lunch.start + offset * 1000
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,owner_confirmed,confidence)
                VALUES(1,?,?,?,'S2',?,'owner',1,1)
                """, arguments: [begin, begin + 5000, lunch.start, jordan])
        }

        let biscuit = try person("Biscuit", kind: "pet")
        try link(vet.id, biscuit)
        try fact(biscuit, "breed", "Golden retriever", sources: [(vet, 40, "He’s a golden retriever, three years old in June.", "You")])
        try fact(biscuit, "vet", "Dr. Patel at Maple Street Animal Clinic", sources: [
            (vet, 15, "Dr. Patel at Maple Street will see Biscuit at ten.", "You")])
        try fact(biscuit, "food", "Salmon kibble, one cup twice a day", owner: true)
        try fact(biscuit, "weight", "68 lb", sources: [(vet, 380, "He’s down to sixty-eight pounds, which is right where we want him.", "Vet")])

        // Theo Marsh, for the person page's busier states: five conversations over two months (Recent shows three, then
        // "All 5"), eight details (the card shows five, then "All 8 details"), an About paragraph as the lede, and
        // "Theo Marsch", an unnamed duplicate with one conversation, so the page offers Merge.
        // Short real gists, so the rows show their gist line (a gist that repeats the title is hidden).
        let theoTalks = try [conversation("Bike fitting at Cascade", gist: "Theo set the saddle lower and swapped the stem.", daysAgo: 1, hour: 17),
                             conversation("Block party planning", gist: "Theo will bring the grill; Sam is asking the city about the permit.", daysAgo: 6, hour: 18),
                             conversation("Nora’s first ride", gist: "Nora rode the length of the street without training wheels.", daysAgo: 18, hour: 10),
                             conversation("Trail run on the ridge", gist: "Ten miles on the ridge; Theo wants to try the long loop next.", daysAgo: 33, hour: 7),
                             conversation("Borrowing the tile saw", gist: "Theo needs the saw back by Friday for his own bathroom.", daysAgo: 52, hour: 11)]
        let theo = try person("Theo Marsh", kind: "person")
        // PPH1: Theo and Biscuit have photos (stand-ins); Jordan keeps initials.
        try PersonPhotos.set(db, person: theo, image: PersonPhotoSample.jpeg(hue: 0.33, symbol: "person.fill"), at: 1)
        try PersonPhotos.set(db, person: biscuit, image: PersonPhotoSample.jpeg(hue: 0.08, symbol: "dog.fill"), at: 1)
        for talk in theoTalks { try link(talk.id, theo) }
        try fact(theo, "relationship", "Neighbor two doors down", owner: true)
        try fact(theo, "birthday", "June 2", owner: true, observedOn: "--06-02", precision: "month_day")
        try fact(theo, "lives_in", "Maple Street", owner: true)
        try fact(theo, "employer", "Cascade Bike Co.", sources: [(theoTalks[0], 120, "I’ve been fitting bikes at Cascade for six years now.", "Theo Marsh")])
        try fact(theo, "partner", "Sam", owner: true)
        try fact(theo, "kids", "Nora", owner: true)
        try fact(theo, "hobby", "Trail running", sources: [(theoTalks[3], 30, "I run the ridge trail most Saturdays.", "Theo Marsh")])
        try fact(theo, "coffee", "Cortado", owner: true)
        // The paragraph counts only while it matches these details and the chosen model, as ProfileSnapshot.load checks.
        let stored = try ProfileStore.facts(db, person: theo)
        let current = stored.filter { $0.field == "relationship" } + stored.filter { $0.field != "relationship" }
        let input = ProfileSummaries.input(name: "Theo Marsh", isPet: false, isSelf: false,
                                           groups: ProfileSections.group(current, contact: [], isPet: false))
        let about = "Theo lives two doors down on Maple Street with Sam and their daughter Nora. Theo fits bikes at "
            + "Cascade Bike Co. and runs the ridge trail most Saturdays."
        try ProfileSummaries.save(db, person: theo, ProfileSummary(hash: ProfileSummaries.hash(input, model: AIPreferences.model(for: .people)),
                                                                  sections: ["about": about], placements: [:]))
        let porch = try conversation("Porch light question", daysAgo: 12, hour: 19)
        try db.execute(sql: "INSERT INTO person(name,owner_named,kind) VALUES('Theo Marsch',0,'person')")
        try link(porch.id, db.lastInsertedRowID)
    }

    static func seed(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM conversation_thread WHERE thread_id=2; DELETE FROM thread WHERE id=2")
        let now = Date()
        let calendar = Calendar.current
        func ms(daysAgo: Int, hour: Int) -> Int64 {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now))!
            return Int64(calendar.date(bySettingHour: hour, minute: 10, second: 0, of: day)!.timeIntervalSince1970 * 1000)
        }
        func day(_ daysAgo: Int) -> String {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: calendar.date(byAdding: .day, value: -daysAgo, to: now)!)
        }
        let titles: [(Int, String, Int)] = [
            (0, "Footing photos and the pour", 8), (2, "Cedar or composite for the deck", 9), (5, "Permit office call", 10),
            (6, "Stain colors", 15), (8, "First walk-through of the deck", 11), (3, "Carpool for next week", 17),
            (4, "Lumber for the raised beds", 14), (7, "Call about the railing", 13), (9, "Quote from the second contractor", 16)]
        for (i, entry) in titles.enumerated() {
            let id = i + 2, start = ms(daysAgo: entry.0, hour: entry.2)
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,?,'closed')", arguments: [id, start, start + 600_000, day(entry.0)])
            let body = "{\"title\":\"\(entry.1)\",\"gist\":\"\(entry.1).\"}"
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,1)", arguments: [String(id), body])
        }
        let people = ["Daniel", "Jen", "Ms. Ortiz", "Ray", "Marcus"]
        for (i, name) in people.enumerated() { try db.execute(sql: "INSERT INTO person(id,name,owner_named) VALUES(?,?,0)", arguments: [i + 3, name]) }
        // Dan (2) is in the deck conversations; the rest are spread over the others.
        for c in [1, 2, 3, 4, 5, 6] { try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,2,1)", arguments: [c]) }
        for (p, cs) in [(3, [7]), (4, [8, 9]), (5, [4, 6]), (6, [8]), (7, [9, 10])] { for c in cs { try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [c, p]) } }
        // Topics: two pinned, four plain, three hidden.
        let topics: [(Int, String, Int, Int, [Int])] = [
            (3, "Deck rebuild", 1, 0, [2, 3, 4, 5, 6, 1]), (4, "Club science", 1, 0, [8, 9]),
            (5, "Carpool", 0, 0, [7]), (6, "Garden beds", 0, 0, [8]), (7, "Raised beds", 0, 0, [8, 9]),
            (8, "Lumber and hardware prices", 0, 0, [3, 8]), (9, "Dock repair", 0, 1, []), (10, "Birthday party", 0, 1, []), (11, "Taxes", 0, 1, [])]
        for t in topics {
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named,pinned,hidden,last_seen) VALUES(?,?,?,?,?,?)", arguments: [t.0, t.1, t.3 == 1 ? 1 : 0, t.2, t.3, ms(daysAgo: 0, hour: 8)])
            for c in t.4 { try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread VALUES(?,?,1)", arguments: [c, t.0]) }
        }
    }
}
#endif
