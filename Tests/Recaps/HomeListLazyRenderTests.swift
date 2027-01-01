import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// A ForEach element under the List must be one view. With an `if`/`else` at the top, the List cannot count
/// rows without building every card in a large library. Home builds only about the rows in view.
@MainActor final class HomeListLazyRenderTests: XCTestCase {
    private func history(days: Int, perDay: Int, now: Date = .now) -> [RecapConversation] {
        let calendar = Calendar.current
        var cards: [RecapConversation] = []
        var id: Int64 = 1
        for day in 0..<days {
            let date = calendar.date(byAdding: .day, value: -day, to: calendar.startOfDay(for: now))!
            for index in 0..<perDay {
                let start = Int64(date.addingTimeInterval(Double(8 * 3600 + index * 1800)).timeIntervalSince1970 * 1000)
                let line = TranscriptChunk(id: id, segmentID: id, start: Double(start) / 1000, end: Double(start) / 1000 + 30,
                                           text: "Talk \(id).", audioPath: "fixture")
                var card = RecapConversation(id: "talk-\(id)", startMilliseconds: start, endMilliseconds: start + 600_000,
                                             lines: [line], conversationID: id, aiTitle: "Talk \(id)", aiGist: "What was said in talk \(id).")
                card.placeName = nil
                cards.append(card)
                id += 1
            }
        }
        return cards.sorted { $0.startMilliseconds > $1.startMilliseconds }
    }

    func testHomeBuildsOnlyTheRowsInView() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let cards = history(days: 40, perDay: 10)
        let home = RecapsList(conversations: cards, updatedAt: .now, playback: nil, sample: true,
                              transcriptionProgress: [], overallTranscription: nil, transcriptionBusy: false,
                              transcriptionWaitReason: nil, transcriptionAudioTime: nil, needsPairing: false,
                              dayPage: DaySample.source(cards), foldsProcessing: false, initialProcessingOpen: false)
        let size = CGSize(width: 466, height: 678)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = .compact
        let host = UIHostingController(rootView: home.environment(\.horizontalSizeClass, .compact).frame(width: size.width, height: size.height))
        HomeListRow.cardsBuilt = []
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        host.view.layoutIfNeeded()
        let built = HomeListRow.cardsBuilt.count
        XCTAssertGreaterThan(built, 0, "Home shows cards")
        // About ten rows fit; the List builds a few screens ahead. Before the fix it built all 400.
        XCTAssertLessThan(built, 100, "Home built cards for \(built) of \(cards.count) conversations")
    }

    private func storedHistory(days: Int, perDay: Int) throws -> [RecapConversation] {
        let database = try RecapDatabase(path: ":memory:")
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','large-home-fixture',1,'apple_fm','fixture',1,1,'device',1)")
            for day in 0..<days {
                let date = calendar.date(byAdding: .day, value: -day, to: today)!
                let label = date.formatted(.iso8601.year().month().day().dateSeparator(.dash))
                let dayStart = Int64(date.timeIntervalSince1970 * 1_000)
                for index in 0..<perDay {
                    let id = Int64(day * perDay + index + 1)
                    let start = dayStart + Int64(3_600_000 + index * (43_200_000 / perDay))
                    try db.execute(sql: "INSERT INTO segment(id,uid,start_time) VALUES(?,?,?)", arguments: [id, "large-home-\(id)", Double(start) / 1000])
                    try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,?)",
                                   arguments: [id, Double(start) / 1000, Double(start + 5_000) / 1000, "A synthetic transcript.", "fixture"])
                    try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,?,'closed')",
                                   arguments: [id, start, start + 10_000, label])
                    try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,1)",
                                   arguments: [String(id), #"{"title":"Sample conversation","gist":"A synthetic finished recap for a performance check."}"#])
                }
            }
        }
        let repository = try TranscriptRepository(database: database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false)
        return ConversationGrouping.foldOngoing(try repository.recapSnapshot().conversations)
    }


    func testLargeStoredHomeBuildsOnlyNearbyCardsInBothLayouts() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreLaunch(); restoreSidebar() }
        let cards = try storedHistory(days: 730, perDay: 10)
        XCTAssertEqual(cards.count, 7_300)
        XCTAssertTrue(cards.allSatisfy { $0.hasFinalRecap && !$0.isAmbient && !$0.isOngoing })
        let items = cards.map {
            SegmentTranscriptionProgress(segmentID: $0.conversationID!, importID: nil,
                                         start: $0.startMilliseconds, end: $0.endMilliseconds,
                                         progress: .init(completed: 10, total: 10), pending: false)
        }
        let visible = ConversationGrouping.visible(cards, showNotConversations: false, bookmarkedOnly: false)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let layouts: [(UserInterfaceSizeClass, CGFloat)] = [(.compact, 466), (.regular, 836)]
        for (sizeClass, width) in layouts {
            let previous = scene.windows.first { $0.isKeyWindow }
            let window = UIWindow(windowScene: scene)
            let size = CGSize(width: width, height: 678)
            let pendant = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: nil,
                                             storageStatus: "", warning: nil, pause: .recording, pauseLength: .oneHour,
                                             pauseOutcome: nil, now: UInt64(Date.now.timeIntervalSince1970 * 1000))
            let home = RecapsList(conversations: visible, updatedAt: .now, playback: nil, sample: false,
                                  transcriptionProgress: items, pendantPreview: pendant, dayPage: DaySample.source(cards),
                                  allConversations: cards)
            let host = UIHostingController(rootView: home.environment(\.horizontalSizeClass, sizeClass)
                .environment(\.scenePhase, .active).frame(width: size.width, height: size.height))
            window.frame = .init(origin: .zero, size: size)
            window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
            HomeListRow.cardsBuilt = []
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            host.view.layoutIfNeeded()

            let seen = HomeListRow.cardsBuilt
            let nearTop = Set(RecapDayGroup.make(visible).prefix(5).flatMap { $0.conversations.map(\.id) })
            print("LARGE HOME \(sizeClass): built \(seen.count) of \(cards.count) cards")
            XCTAssertFalse(seen.isEmpty, "the test must actually render stored cards")
            XCTAssertTrue(seen.isSubset(of: nearTop), "opening Home must not build cards from distant sections")
            XCTAssertLessThan(seen.count, 50, "allow more than a screen of prefetch without work scaling with history")
        }
    }

    func testOngoingPartsAreRowsOnlyWhileOpen() {
        var talk = RecapConversation(id: "ongoing", startMilliseconds: 0, endMilliseconds: 3_600_000, lines: [], conversationID: 7)
        let parts = [RecapConversation(id: "a", startMilliseconds: 0, endMilliseconds: 1_800_000, lines: [], conversationID: 7),
                     RecapConversation(id: "b", startMilliseconds: 1_800_000, endMilliseconds: 3_600_000, lines: [], conversationID: 8)]
        talk.ongoingParts = parts.map(OngoingPart.init)
        let single = RecapConversation(id: "single", startMilliseconds: 4_000_000, endMilliseconds: 4_600_000, lines: [], conversationID: 9)
        let closed = HomeListRow.rows([talk, single], expanded: [])
        XCTAssertEqual(closed.map(\.id), [talk.id, single.id], "a row's identity is the id scrollTo(selection) uses")
        XCTAssertEqual(closed.map(\.tag), [talk.listKey, single.listKey], "a row's selection tag is its listKey")
        let open = HomeListRow.rows([talk, single], expanded: [talk.listKey])
        XCTAssertEqual(open.map(\.tag), [talk.listKey, talk.listKey + "#part-0", talk.listKey + "#part-1800000", single.listKey])
        XCTAssertEqual(Set(open.map(\.id)).count, open.count, "row ids are unique")
        XCTAssertNil(open.first?.part)
        XCTAssertEqual(open[1].part?.start, 0)
    }
}
