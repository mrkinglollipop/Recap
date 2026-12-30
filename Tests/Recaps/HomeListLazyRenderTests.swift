import XCTest
import SwiftUI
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
