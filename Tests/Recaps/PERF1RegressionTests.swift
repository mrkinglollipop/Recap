import XCTest
import GRDB
import SwiftUI
import UIKit
@testable import Recap

@MainActor final class PERF1RegressionTests: XCTestCase {
    func testSearchOpensLastLineOfThreeHourRecapInViewport() async throws {
        // Keep this render independent from the process-wide performance fixture. The shared
        // library has background presentation work owned by other PERF1 cases, so tearing down a
        // hosted search while that work is changing phase can surface as failed(deinit).
        var stage = "library"
        do {
        let library = try PerformanceLibrary.Library()
        let card = try XCTUnwrap(library.conversations.first)
        let last = try XCTUnwrap(card.lines.last)
        let focus = RecapLineFocus(segmentID: last.segmentID, startMilliseconds: Int64((last.start * 1000).rounded()), request: 1)
        stage = "host"
        let screen = NavigationStack { RecapView(conversation: card, playback: nil, focus: focus) }
        try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
            stage = "search"
            var target: LiveAccessibility.Node?
            for _ in 0..<40 {
                target = LiveAccessibility.elements(in: view).first { $0.label.contains(last.text) && $0.isButton }
                if let target, target.object.accessibilityFrame.intersects(view.window!.frame) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let node = try XCTUnwrap(target, "A distant search result must materialize its lazy row")
            XCTAssertTrue(node.object.accessibilityFrame.intersects(view.window!.frame), "The focused last line must be visible")
            XCTAssertTrue(node.isSelected)
            XCTAssertEqual(node.object.accessibilityHint, "Plays audio from this line")
            stage = "draw"
            let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
            }
            // The evidence goes to a temp folder (always there and writable on any runner, unlike the repository
            // checkout, which Xcode Cloud has no PERF1-evidence folder in) and into the result bundle as an attachment.
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("final-search-focus.png")
            stage = "write"
            let png = try XCTUnwrap(image.pngData())
            try png.write(to: output)
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "final-search-focus"
            attachment.lifetime = .keepAlways
            self.add(attachment)
            stage = "teardown"
        }
        stage = "done"
        } catch {
            XCTFail("PERF1 search threw at stage \(stage): \(error)")
            throw error
        }
    }

    func testLargeLibraryUsesRealStoresAndLongTranscripts() throws {
        let library = try PerformanceLibrary.Library()
        XCTAssertEqual(library.conversations.count, 400)
        XCTAssertEqual(Set(library.conversations.map { Calendar.current.startOfDay(for: $0.start) }).count, 60)
        XCTAssertEqual(library.conversations.filter { $0.length >= 10_800 }.map(\.length).sorted(), [10_800, 12_600, 14_400])
        XCTAssertEqual(library.conversations.first?.lines.count, 1080)
        try library.database.queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM person WHERE is_self=0"), 150)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM thread"), 300)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM summary"), 400)
            let detail = try ProcessingStore(database: library.database).recapDetail(db, conversationID: 1, importID: nil, startTime: 0, endTime: Int64.max)
            let content = RecapSummaryContent(detail: detail, conversation: library.conversations[0])
            XCTAssertEqual(content.sections.count, 36)
            XCTAssertGreaterThanOrEqual(SummaryNames.mentions(in: content.gist ?? "", people: content.people).count, 5)
        }
    }

    func testDayBucketsKeepEveryCardAndStableOrderAcrossReloads() throws {
        let cards = PerformanceLibrary.shared.conversations
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let groups = RecapDayGroup.make(cards, calendar: calendar)
        XCTAssertEqual(RecapDayGroup.make(cards, calendar: .current).count, 60)
        XCTAssertEqual(Set(groups.map(\.id)), Set(cards.map { calendar.startOfDay(for: $0.start) }))
        XCTAssertEqual(groups.flatMap(\.conversations).count, cards.count)
        XCTAssertEqual(Set(groups.flatMap(\.conversations).map(\.id)), Set(cards.map(\.id)))
        XCTAssertEqual(groups.map(\.id), groups.map(\.id).sorted(by: >))
        for group in groups {
            XCTAssertTrue(group.conversations.allSatisfy { calendar.startOfDay(for: $0.start) == group.id })
            XCTAssertEqual(group.conversations.map(\.start), group.conversations.map(\.start).sorted(by: >))
        }
        XCTAssertEqual(RecapDayGroup.make(Array(cards.reversed()), calendar: calendar).flatMap(\.conversations).map(\.id), groups.flatMap(\.conversations).map(\.id))
    }

    func testReusableNameMatcherKeepsAmbiguityWordBoundariesAndFreshRanges() {
        let people: [ProcessingStore.NamedPerson] = [.init(id: 2, name: "Dana Lee"), .init(id: 3, name: "Dana Kim"), .init(id: 4, name: "Élodie Martin")]
        let matcher = SummaryNames.Matcher(people: people)
        for text in ["Dana Lee and Élodie agreed. Dana will call.", "👋 Élodie Martin, Dana Kim. Dana Lee's plan.", "Danabot Dana Élodie's plan"] {
            let matches = matcher.mentions(in: text)
            XCTAssertEqual(matches, SummaryNames.mentions(in: text, people: people))
            XCTAssertTrue(matches.allSatisfy { !text[$0.range].isEmpty })
        }
        XCTAssertEqual(matcher.mentions(in: "Dana and Élodie").map(\.personID), [4])
        XCTAssertTrue(SummaryNames.Matcher(people: []).mentions(in: "Élodie").isEmpty)
    }

    func testPresentationRefreshKeepsLinkedConversationTitlesCurrent() async throws {
        let library = try PerformanceLibrary.Library()
        let database = library.database
        let model = PeopleTopicsModel(database: database)
        await model.reloadForPresentation()
        XCTAssertEqual(model.people.filter { !$0.isSelf }.count, 150)
        XCTAssertEqual(model.topics.count, 300)
        let revision = model.revision
        try await database.queue.write { db in
            try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.title','A revised recap') WHERE scope='conversation' AND scope_key='1'")
        }
        await model.reloadForPresentation()
        XCTAssertGreaterThan(model.revision, revision)
        XCTAssertEqual(try model.store?.conversations(person: 2).first?.title, "A revised recap")
        _ = model.perform { try $0.renamePerson(id: 2, to: "Person renamed") }
        await model.reloadForPresentation()
        XCTAssertTrue(model.people.contains { $0.id == 2 && $0.name == "Person renamed" })
        _ = model.perform { try $0.renamePerson(id: 2, to: "Person 001") }
    }

    func testDeferredShareKeepsTheEntireLongRecordingAndExistingMarkdown() async throws {
        let library = PerformanceLibrary.shared
        let card = try XCTUnwrap(library.conversations.first)
        let detail = try await library.database.queue.read {
            try ProcessingStore(database: library.database).recapDetail($0, conversationID: 1, importID: nil, startTime: card.startMilliseconds, endTime: card.endMilliseconds)
        }
        let exported = try await RecapMarkdownShare(conversation: card, detail: detail).prepared()
        XCTAssertEqual(exported.text, RecapMarkdown.recap(card, detail: detail))
        XCTAssertEqual(exported.fileName, "library-recap-001.md")
        XCTAssertTrue(exported.text.contains("Planning 36"))
        XCTAssertTrue(exported.text.contains("item 1080"))
    }

    /// Audit 2 #12: Home's hold menu has no loaded recap, so its share must read the recap itself
    /// and match the recap page's share, not send only the title, date and transcript.
    func testHomeShareWithoutLoadedDetailMatchesRecapPageShare() async throws {
        let library = PerformanceLibrary.shared
        let card = try XCTUnwrap(library.conversations.first)
        let detail = try ProcessingStore(database: library.database).recapDetail(for: card)
        XCTAssertNotNil(detail.summarySections)
        let fromRecap = try await RecapMarkdownShare(conversation: card, detail: detail).prepared()
        let fromHome = try await RecapMarkdownShare(conversation: card, detail: ProcessingStore.RecapDetail(),
                                                    database: library.database).prepared()
        XCTAssertEqual(fromHome.text, fromRecap.text)
        XCTAssertNotEqual(fromHome.text, RecapMarkdown.recap(card, detail: ProcessingStore.RecapDetail()))
    }

    func testAskPresentationRefreshKeepsDraftAndCurrentSelection() async throws {
        let library = try PerformanceLibrary.Library()
        let model = library.coordinator()
        model.draft = "Keep my unfinished question"
        model.open()
        await model.reloadForPresentation()
        XCTAssertEqual(model.threads.count, 80)
        XCTAssertEqual(model.draft, "Keep my unfinished question")
        let thread = try XCTUnwrap(model.threads.first)
        model.select(thread)
        await model.reloadForPresentation()
        XCTAssertEqual(model.threadID, thread.id)
        XCTAssertEqual(model.exchanges.count, 1)
    }
}
