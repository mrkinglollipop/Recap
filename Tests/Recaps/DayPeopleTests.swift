import XCTest
import GRDB
@testable import Recap

/// People on Today: who gets a bubble, in what order, how many fit before "+N", and which People lines move to a sheet.
final class DayPeopleTests: XCTestCase {
    func testReadsLinkedPeopleNeverTheOwnerInAlphabeticalOrder() throws {
        let db = try RecapDatabase(path: ":memory:")
        try db.queue.write { db in
            for (id, start) in [(1, 1_000), (2, 2_000), (3, 3_000)] {
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'1970-01-01','open')",
                               arguments: [id, start, start + 500])
            }
            try db.execute(sql: "INSERT INTO person(id,name,is_self) VALUES(10,'Me',1),(11,'Jen',0),(12,'Dan Ortiz',0),(13,'Away',0)")
            try db.execute(sql: "UPDATE person SET kind='pet' WHERE id=11")
            // The owner is in every conversation; Jen in the first; Dan in the last two; Away only in one not on this day.
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('journal_replay','owner-edit',0,'journal','owner',0,0,'journal',1)")
            try db.execute(sql: """
                INSERT INTO conversation_person(conversation_id,person_id,run_id)
                SELECT v.column1,v.column2,(SELECT id FROM run LIMIT 1) FROM (VALUES(1,10),(2,10),(3,10),(1,11),(2,12),(3,12)) v
                """)
        }
        let people = try db.queue.read { try DayPeople.read($0, conversations: [1, 2, 3, 2]) }
        XCTAssertEqual(people.map(\.name), ["Dan Ortiz", "Jen"])
        XCTAssertEqual(people.first?.conversationIDs, [2, 3])
        XCTAssertEqual(people.last?.isPet, true)
        // Alphabetical, not by how often they were heard.
        let order = DayPeople.sorted([DayPerson(id: 1, name: "zoe", conversationIDs: [1, 2, 3]), DayPerson(id: 2, name: "Ána", conversationIDs: [1]),
                                      DayPerson(id: 3, name: "Ben", conversationIDs: [1, 2])])
        XCTAssertEqual(order.map(\.name), ["Ána", "Ben", "zoe"])
        XCTAssertEqual(try db.queue.read { try DayPeople.read($0, conversations: []) }, [])
    }

    func testSignatureChangesForTagsAndNamesNotForUntaggedTurns() throws {
        let db = try RecapDatabase(path: ":memory:")
        try db.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,end_time,uid,audio_path) VALUES(1,0,60000,'people-sig','fixture.opuslog');
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,0,60000,'1970-01-01','open');
                INSERT INTO person(id,name,is_self) VALUES(11,'Jen',0);
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,0,1000,0,'S1');
                """)
        }
        let signature = { try db.queue.read { try DayPeople.signature($0, conversations: [1]) } }
        let first = try signature()
        // A new untagged turn (a talk still recording) changes nothing the bubbles show.
        try db.queue.write { try $0.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,1000,2000,0,'S1')") }
        XCTAssertEqual(try signature(), first)
        // Tagging a voice does.
        try db.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET person_id=11 WHERE start_time=1000") }
        let tagged = try signature()
        XCTAssertNotEqual(tagged, first)
        // So does the same person tagged in a second conversation of the day.
        try db.queue.write { try $0.execute(sql: """
            INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(2,900000,960000,'1970-01-01','open');
            INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id) VALUES(1,900000,901000,0,'S1',11);
            """) }
        let both = { try db.queue.read { try DayPeople.signature($0, conversations: [1, 2]) } }
        XCTAssertTrue(try both().contains("v2:11"))
        // So does a rename.
        try db.queue.write { try $0.execute(sql: "UPDATE person SET name='Jenny' WHERE id=11") }
        XCTAssertNotEqual(try signature(), tagged)
        XCTAssertEqual(try db.queue.read { try DayPeople.signature($0, conversations: []) }, [])
    }

    func testFoldsToWhatFitsWithTheLastPlaceForMore() {
        // 60 pt bubbles, 8 apart: 300 pt fits 4.
        XCTAssertEqual(DayPeople.folded(count: 4, width: 300, bubble: 60, spacing: 8).more, 0)
        let folded = DayPeople.folded(count: 8, width: 300, bubble: 60, spacing: 8)
        XCTAssertEqual(folded.shown, 3)
        XCTAssertEqual(folded.more, 5)
        XCTAssertEqual(DayPeople.folded(count: 0, width: 300, bubble: 60, spacing: 8).shown, 0)
    }

    func testPeopleLinesMoveToTheirBubbles() {
        let dan = DayPerson(id: 1, name: "Dan Ortiz", conversationIDs: [1])
        let jen = DayPerson(id: 2, name: "Jen", conversationIDs: [2])
        let line = { (text: String) in DayPageContent.Line(text: text, moment: nil) }
        let sections = [DayPageContent.Section(title: "Deck", lines: [line("Dan's crew parks on the street.")]),
                        DayPageContent.Section(title: "People", lines: [line("Dan’s footing photos are due Friday."),
                                                                        line("Jenna called about the lab."),
                                                                        line("Jen drives Monday.")])]
        XCTAssertEqual(DayPeople.lines(sections, person: dan).map(\.text), ["Dan’s footing photos are due Friday."])
        XCTAssertEqual(DayPeople.lines(sections, person: jen).map(\.text), ["Jen drives Monday."])
        // Only the line that names no one in a bubble stays in People; other sections are untouched.
        let shown = DayPeople.sections(sections, people: [dan, jen])
        XCTAssertEqual(shown.map(\.title), ["Deck", "People"])
        XCTAssertEqual(shown.last?.lines.map(\.text), ["Jenna called about the lab."])
        XCTAssertEqual(DayPeople.sections(sections, people: []).count, 2)
        XCTAssertEqual(DayPerson(id: 3, name: " Maya Rivera", conversationIDs: []).shortName, "Maya")
        // Whole words only: "Ann Lee" is not inside "Joann Leeds".
        let ann = DayPerson(id: 4, name: "Ann Lee", conversationIDs: [])
        XCTAssertFalse(DayPeople.mentions("Joann Leeds called about the lab.", person: ann))
        XCTAssertTrue(DayPeople.mentions("You and Ann Lee split the bill.", person: ann))
    }

    func testInitialsTakeTheFirstAndLastNames() {
        XCTAssertEqual(DayPersonFace.initials("Dan Ortiz"), "DO")
        XCTAssertEqual(DayPersonFace.initials("Jen"), "J")
        XCTAssertEqual(DayPersonFace.initials("Dr. Maya Rivera"), "MR")
    }
}
