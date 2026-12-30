#if DEBUG
import SwiftUI
import GRDB

/// Explicit in-memory UI-test fixture, sharing the production collection model and card list.
enum ORGBSample {
    static let titles = ["Countertop quotes with Dana", "Plumber walk-through", "Tile samples at the showroom", "Existing kitchen plans"]
    static func seed(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM conversation; DELETE FROM transcript_chunk")
        let today = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        for (index, title) in titles.enumerated() {
            let id = index + 10, start = today + Double(12 - index) * 3600
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2026-11-13','closed')", arguments: [id, Int64(start * 1000), Int64((start + 600) * 1000)])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')", arguments: [start, start + (index == 0 ? 20 : 600), title])
            // The first card (id 10) also has a short talk with a four-minute quiet stretch, so the screen tour's
            // Separate stop has lines to cut and a pause note to show.
            if index == 0 {
                for (offset, line) in [(30.0, "Dana: The quartz quote came in under budget."), (90.0, "Me: Then we keep the island as drawn."),
                                       (150.0, "Dana: I'll ask about the edge profile."), (420.0, "Me: Now the plumber is here."),
                                       (480.0, "Plumber: The sink line can move left a foot.")] {
                    try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')",
                                   arguments: [start + offset, start + offset + 20, line])
                }
                try seedSeparateLandmarks(db, start: Int64(start * 1000))
            }
            let body = String(decoding: try JSONSerialization.data(withJSONObject: ["title": title, "gist": "Review the kitchen plans with Dana."]), as: UTF8.self)
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,1)", arguments: [String(id), body])
        }
        try db.execute(sql: "INSERT INTO collection(id,uid,name,created_at) VALUES(1,'orgb-kitchen','Kitchen remodel',1); INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(1,13,1)")
        // Organize part 1: a folder tagged red holds whatever is tagged red, with nothing filed by hand.
        try db.execute(sql: "INSERT INTO collection(id,uid,name,created_at) VALUES(2,'orgb-work','Work',0); INSERT INTO collection_color(collection_id,color) VALUES(2,'red')")
    }
    /// The Separate stop's landmarks: home until just after the quiet stretch, then the stone gallery, and the plumber's
    /// calendar visit, so the tour shows place headers, the departure, pause and event notes, a suggested cut and the
    /// unfolded outline (SEP6).
    private static func seedSeparateLandmarks(_ db: Database, start: Int64) throws {
        let visit = try db.columns(in: "place_visit").map(\.name), place = try db.columns(in: "place").map(\.name)
        if visit.contains("place_id"), place.contains("name") {
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(1,'Home',40.0,-74.0,0),(2,'Stone Gallery',40.01,-74.01,0)")
            try db.execute(sql: """
                INSERT INTO place_visit(arrival,departure,lat,lon,accuracy,received_at,evaluated,place_id)
                VALUES(?,?,40.0,-74.0,20,0,1,1),(?,?,40.01,-74.01,20,0,1,2)
                """, arguments: [start - 3_600_000, start + 200_000, start + 300_000, start + 3_600_000])
        }
        if try db.tableExists("calendar_event") {
            try db.execute(sql: "INSERT INTO calendar_event(event_id,occurrence,title,start_time,end_time) VALUES('orgb-plumber',0,'Plumber walk-through',?,?)",
                           arguments: [start + 360_000, start + 1_800_000])
        }
    }
    @MainActor static func makeFixer() -> ConversationFixer {
        let fixer = ConversationFixer(actions: .init(combine: { _, _ in .init(id: 0) }, separate: { _, _ in .init(id: 0) },
                                                     markNotConversation: { _, _ in .init(id: 0) }, undo: { _ in },
                                                     joins: { _, _ in [] }, rename: { _, _ in nil }), toasts: FixToasts())
        fixer.setBookmark = { _, _ in }
        return fixer
    }
}

struct ORGBSampleHome: View {
    @Binding var sidebarState: RecapSidebarState
    /// The Files tab's copy of the fixture (folders at the root).
    var library: FilesLibraryEntry? = nil
    @Environment(\.collections) private var collections
    @State private var cards: [RecapConversation] = []
    /// The production ⋯ and hold menus include the fixes (Bookmark, Combine With…, Not a Conversation); without a
    /// fixer the menu is shorter than the one people use, so it is not suitable for testing hold and drag.
    /// MENU2: Rename, Select Lines and Delete are included too. The rows are inert and do not write to
    /// the owner's database or call TranscriptsModel.
    @StateObject private var fixer = ORGBSample.makeFixer()
    var body: some View {
        RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true, needsPairing: false,
                   onDelete: { _, _ in }, fixer: fixer,
                   sharedSidebarState: $sidebarState, library: library)
            .task(id: collections == nil) {
                guard let collections else { return }
                // No files are read: every fixture segment has transcript text and no audio path.
                cards = (try? TranscriptRepository(database: collections.store.database, root: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ORGB-fixture"), rewriteAfterCommit: false).recapConversations()) ?? []
            }
    }
}
#endif
