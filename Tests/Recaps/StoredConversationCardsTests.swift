import XCTest
import GRDB
import SwiftUI
@testable import Recap

/// RC1 fixtures write the stored contract directly: PR1 and a provider are not prerequisites.
final class StoredConversationCardsTests: XCTestCase {
    private func fixture() throws -> SearchFixture {
        let f = try SearchFixture()
        try f.chunk("Transcript opening. Transcript preview.", f.t(0.001), f.t(5.001), announce: false)
        try f.chunk("A later line.", f.t(10), f.t(15), announce: false)
        try f.chunk("Radio chatter. Ambient transcript words.", f.t(30), f.t(35), announce: false)
        try f.database.queue.write { db in
            // A gap under two minutes must still respect the stored separation.
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,ambient) VALUES(41,?,?,'2026-05-28','closed',0),(42,?,?,'2026-05-28','closed',1)",
                           arguments: [f.t(0.001), f.t(15), f.t(30), f.t(35)])
        }
        try f.summary(41, body: #"{"title":"Deck plans","gist":"Cedar boards arrive Saturday."}"#)
        try f.summary(42, body: #"{"title":"Radio summary","gist":"This gist must not appear in the ambient row."}"#)
        return f
    }

    private func cards(_ f: SearchFixture) throws -> [RecapConversation] {
        try TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory,
                                 rewriteAfterCommit: false).recapConversations()
    }

    func testStoredRowsUseAITitleGistAndMillisecondSpans() throws {
        let f = try fixture(), values = try cards(f)
        XCTAssertEqual(values.count, 2, "Stored rows override the old two-minute grouping")
        let card = try XCTUnwrap(values.first)
        XCTAssertEqual(card.id, "text-1")
        XCTAssertEqual(card.conversationID, 41)
        XCTAssertEqual(card.title, "Deck plans")
        XCTAssertEqual(card.preview, "Cedar boards arrive Saturday.")
        XCTAssertEqual(card.startMilliseconds, f.t(0.001))
        XCTAssertEqual(card.endMilliseconds, f.t(15))
        XCTAssertEqual(card.lines.map(\.id), [1, 2])
        XCTAssertEqual(values[1].lines.map(\.id), [3])
        XCTAssertTrue(values[1].isAmbient)
        XCTAssertFalse(card.isAmbient)
    }

    func testHomeCardUsesTheStoredPlaceName() throws {
        let f = try fixture()
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(99,'Back yard',0,0,0)")
            try db.execute(sql: "UPDATE conversation SET place_id=99 WHERE id=41")
        }
        let card = try XCTUnwrap(cards(f).first)
        XCTAssertEqual(card.placeName, "Back yard")
        XCTAssertTrue(card.homeMeta.hasSuffix("Back yard"))
    }

    /// LOC3: a place the owner never named shows Apple Maps' name, as the map row does; the owner's name wins.
    func testHomeCardFallsBackToTheAppleMapsName() throws {
        let f = try fixture()
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,map_name,lat,lon,created_at) VALUES(99,'Maple Framing',0,0,0)")
            try db.execute(sql: "UPDATE conversation SET place_id=99 WHERE id=41")
        }
        XCTAssertEqual(try XCTUnwrap(cards(f).first).placeName, "Maple Framing")
        try f.database.queue.write { db in try db.execute(sql: "UPDATE place SET name='Tess''s frame shop' WHERE id=99") }
        XCTAssertEqual(try XCTUnwrap(cards(f).first).placeName, "Tess's frame shop")
    }

    func testMissingMalformedOrPartialSummaryNeverExposesTranscriptAsMetadata() throws {
        let f = try fixture()
        try f.database.queue.write { db in try db.execute(sql: "DELETE FROM summary WHERE scope_key='41'") }
        var card = try XCTUnwrap(cards(f).first)
        XCTAssertEqual(card.title, "Writing recap…")
        XCTAssertEqual(card.preview, "")
        try f.summary(41, body: "not JSON")
        XCTAssertEqual(try cards(f).first?.title, "Writing recap…")
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope_key='41'", arguments: [#"{"title":"AI title only"}"#])
        }
        card = try XCTUnwrap(cards(f).first)
        XCTAssertEqual(card.title, "Writing recap…")
        XCTAssertEqual(card.preview, "")
    }

    func testStoredGenericAndBlankTitlesUseSummaryThenTranscriptWhileReprocessing() throws {
        let f = try fixture()
        for placeholder in ["Conversation", "  conversation \n", "   "] {
            let body = String(decoding: try JSONSerialization.data(withJSONObject: ["title": placeholder, "gist": "Saturday trip with Dana. Pack lunch."]), as: UTF8.self)
            try f.database.queue.write { db in
                try db.execute(sql: "UPDATE summary SET body=? WHERE scope_key='41'", arguments: [body])
            }
            XCTAssertEqual(try cards(f).first?.title, "Saturday trip with Dana")
        }
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=? WHERE scope_key='41'", arguments: [#"{"title":"Conversation"}"#])
        }
        XCTAssertEqual(try cards(f).first?.title, "Writing recap…")
        try f.database.queue.write { try $0.execute(sql: "DELETE FROM summary WHERE scope_key='41'") }
        XCTAssertEqual(try cards(f).first?.title, "Writing recap…", "A pending reprocess never exposes provisional transcript text")
    }

    func testUnbuiltChunksAndAudioRemainInFallbackWithoutDuplicatingStoredLines() throws {
        let f = try fixture()
        try f.chunk("Still awaiting the builder. More words.", f.t(300), f.t(305), segment: 2, announce: false)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path) VALUES(3,?,?, 'rc1-audio')",
                           arguments: [Double(f.t(310))/1000, Double(f.t(320))/1000])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(43,?,?,'2026-05-28','merged',41)",
                           arguments: [f.t(0), f.t(35)])
        }
        let values = try cards(f)
        XCTAssertEqual(values.map(\.id), ["text-1", "text-3", "text-4"])
        XCTAssertEqual(values.flatMap(\.lines).map(\.id), [1, 2, 3, 4])
        XCTAssertNil(values[2].conversationID)
        XCTAssertEqual(values[2].endMilliseconds, f.t(305))
        XCTAssertEqual(values[2].title, "Writing recap…")
        // With no builder rows at all, the exact existing grouping remains the source.
        try f.database.queue.write { db in
            try db.execute(sql: "DELETE FROM summary")
            try db.execute(sql: "DELETE FROM conversation WHERE id=43")
            try db.execute(sql: "DELETE FROM conversation")
        }
        XCTAssertEqual(try cards(f).map(\.id), ["text-1", "text-4"])
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path) VALUES(4,?,?, 'rc1-audio-only')",
                           arguments: [Double(f.t(600))/1000, Double(f.t(610))/1000])
        }
        XCTAssertEqual(try cards(f).map(\.id), ["text-1", "text-4"], "FIX1: audio without words does not create or extend a Home card")
    }

    func testOverlappingImportStaysInItsLaneAndNeverBecomesAmbient() throws {
        let f = try fixture()
        let lane = try f.importLane(uid: "rc1-import", recordedAt: f.t(0), duration: 60_000)
        try f.importChunk("Imported sentence. Imported preview.", f.t(1), importID: lane, segment: 2)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,ambient,import_id) VALUES(44,?,?,'2026-05-28','closed',1,?)",
                           arguments: [f.t(0), f.t(60), lane])
        }
        try f.summary(44, body: #"{"title":"Import summary stays separate","gist":"Import gist"}"#)
        let values = try cards(f)
        let imported = try XCTUnwrap(values.first { $0.importID == lane })
        XCTAssertEqual(imported.id, "import-rc1-import")
        // f6bdc65a (REVIEW-HOME): an import's card shows its own recap's title and gist, as Search already did.
        XCTAssertEqual(imported.title, "Import summary stays separate")
        XCTAssertEqual(imported.preview, "Import gist")
        XCTAssertFalse(imported.isAmbient)
        XCTAssertEqual(imported.conversationID,44,"Imported conversations expose their stored identity for owner bookmarks")
        try ConversationBookmarks.set(true,conversation:44,database:f.database)
        XCTAssertTrue(try XCTUnwrap(cards(f).first { $0.importID == lane }).bookmarked)
        XCTAssertEqual(imported.lines.map(\.segmentID), [2])
        XCTAssertEqual(values.first { $0.conversationID == 41 }?.lines.map(\.id), [1, 2])
    }

    func testSiriPrefersSurvivingIDAndOnlyUsesSpanForCardsWithoutIdentity() throws {
        let f = try fixture()
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,merged_into) VALUES(90,0,1,'2026-01-01','merged',41),(91,0,1,'2026-01-01','merged',90)")
        }
        let entity = try XCTUnwrap(SiriEntityStore(database: f.database).conversations(identifiers: ["91"]).first)
        XCTAssertEqual(entity.id, "41", "Siri exposes the surviving database identity")
        var stored = try XCTUnwrap(cards(f).first)
        let span = RecapConversation(id: "audio-77", startMilliseconds: entity.startMs, endMilliseconds: entity.endMs, lines: [])
        // A card whose span changed since the entity was read must still win by identity.
        stored = RecapConversation(id: stored.id, startMilliseconds: f.t(100), endMilliseconds: f.t(110),
                                   lines: stored.lines, conversationID: 41)
        XCTAssertEqual(SiriOpening.conversation(entity, in: [span, stored]), stored)
        XCTAssertEqual(SiriOpening.screenEntity(for: stored, in: [span, stored], entities: [entity])?.id, "41")
        XCTAssertEqual(SiriOpening.conversation(entity, in: [span]), span)
        XCTAssertEqual(SiriOpening.screenEntity(for: span, in: [span], entities: [entity])?.id, "41")
        var other = span; other.conversationID = 999
        XCTAssertNil(SiriOpening.conversation(entity, in: [other]), "A different stored identity cannot be opened by overlap")
        let lane = ConversationEntity(id: "50", title: "Import", gist: "", day: "", place: "", people: [],
                                      startMs: entity.startMs, endMs: entity.endMs, importUID: "rc1-import", subtitle: "")
        var imported = span
        imported = RecapConversation(id: "import-rc1-import", startMilliseconds: imported.startMilliseconds,
                                     endMilliseconds: imported.endMilliseconds, lines: [], importID: 5)
        XCTAssertEqual(SiriOpening.conversation(lane, in: [span, imported]), imported)
    }

    @MainActor func testAmbientRowCollapsesAndOpensExistingRecapInBothPoses() async throws {
        let f = try fixture(), values = try cards(f)
        let ambient = try XCTUnwrap(values.first { $0.isAmbient })
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            // HOM3: hidden conversations live in the Hidden list, not on Home.
            let home = RecapsList(conversations: values, updatedAt: nil, playback: nil, sample: true, initialPage: .hidden)
                .environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
            try await LiveAccessibility.host(home, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                try await Task.sleep(for: .milliseconds(500))
                let nodes = LiveAccessibility.elements(in: view)
                let row = try XCTUnwrap(nodes.first { $0.label == ambient.accessibilityLabel && $0.isButton })
                // AX coordinate conversion can report 44 as 43.999999999999986 points.
                let scale = try XCTUnwrap(view.window).screen.scale
                XCTAssertGreaterThanOrEqual((row.object.accessibilityFrame.height * scale).rounded() / scale, 44)
                if let shown = values.first(where: { !$0.isAmbient }) { XCTAssertFalse(nodes.contains { $0.label == shown.accessibilityLabel }, "only hidden rows in the Hidden list") }
                XCTAssertFalse(nodes.contains { $0.label.contains("This gist must not appear") })
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().appendingPathComponent("build/rc1-shots")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("stored-home-\(pose).png"))
                try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent("stored-home-\(pose)-tree.txt"), atomically: true, encoding: .utf8)
                XCTAssertTrue(row.object.accessibilityActivate())
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Playback position" }, "Ambient opens the existing recap")
            }
        }
    }
}
