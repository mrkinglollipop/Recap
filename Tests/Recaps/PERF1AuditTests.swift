import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// PERF1: People and Topics load off the main thread. While a database write delays a read, the screen must not
/// present people, topics or conversations as empty. Once the read finishes, the stored rows appear.
@MainActor final class PERF1AuditTests: XCTestCase {
    private static let library = try! PerformanceLibrary.Library()

    /// Holds the database on another thread for `seconds`, like a long processing write.
    private func holdDatabase(seconds: Double) {
        let queue = Self.library.database.queue, held = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? queue.write { _ in held.signal(); Thread.sleep(forTimeInterval: seconds) }
        }
        held.wait()
    }

    private func labels(_ view: UIView) -> [String] { LiveAccessibility.elements(in: view).map(\.label) }
    /// Whole-phrase match, so "400 conversations" doesn't count as "0 conversations".
    private func shows(_ labels: [String], _ text: String) -> Bool {
        let pattern = "(^|[^0-9A-Za-z])" + NSRegularExpression.escapedPattern(for: text) + "($|[^0-9A-Za-z])"
        return labels.contains { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    private func check<V: View>(_ screen: V, loading wrong: [String], loaded expected: String) async throws {
        holdDatabase(seconds: 4)
        try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
            let busy = labels(view)
            for text in wrong {
                XCTAssertFalse(shows(busy, text), "Shown while still loading: \(text) in \(busy)")
            }
            var done: [String] = []
            for _ in 0..<160 {
                done = labels(view)
                if done.contains(where: { $0.contains(expected) }) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(done.contains { $0.contains(expected) }, "\(done)")
            for text in wrong { XCTAssertFalse(shows(done, text), "\(done)") }
        }
    }

    func testPersonPageDoesNotClaimNoConversationsWhileLoading() async throws {
        let library = Self.library, model = PeopleTopicsModel(database: library.database)
        await model.reloadForPresentation()
        try await check(NavigationStack { PersonPage(model: model, ask: library.coordinator(), personID: 2) },
                        loading: ["No Conversations Yet", "0 conversations"], loaded: "Library recap")
    }

    func testTopicPageDoesNotClaimNoConversationsWhileLoading() async throws {
        let library = Self.library, model = PeopleTopicsModel(database: library.database)
        await model.reloadForPresentation()
        try await check(NavigationStack { TopicPage(model: model, ask: library.coordinator(), topicID: 1) },
                        loading: ["No Conversations Yet", "0 conversations"], loaded: "Library recap")
    }

    func testPeopleListDoesNotClaimNoPeopleWhileLoading() async throws {
        let library = Self.library
        try await check(PeopleView(model: PeopleTopicsModel(database: library.database), ask: library.coordinator()),
                        loading: ["No People Yet"], loaded: "Person 001")
    }

    func testTopicsListDoesNotClaimNoTopicsWhileLoading() async throws {
        let library = Self.library
        try await check(TopicsView(model: PeopleTopicsModel(database: library.database), ask: library.coordinator()),
                        loading: ["No Topics Yet"], loaded: "Topic 001")
    }
}
