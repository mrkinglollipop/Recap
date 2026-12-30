import XCTest
@testable import Recap

/// The connector puts facts and decisions from the same topic in one recap section, not two with the same heading.
final class MirrorTopicSectionsTests: XCTestCase {
    private func headings(_ sections: [[String: Any]]) -> [String] { sections.compactMap { $0["heading"] as? String } }

    func testATopicWithFactsAndDecisionsIsOneSection() {
        let sections = MirrorDocument.topicSections([
            (kind: "fact", topic: "Topic B", text: "fact b1"),
            (kind: "decision", topic: "Topic B", text: "decision b"),
            (kind: "fact", topic: "Topic A", text: "fact a"),
            (kind: "fact", topic: "Topic B", text: "fact b2"),
            (kind: "decision", topic: nil, text: "loose decision"),
            (kind: "fact", topic: nil, text: "loose fact"),
            (kind: "promise", topic: "Topic B", text: "commitment")
        ])
        let names = headings(sections)
        XCTAssertEqual(names.count, Set(names.map(RecapTemplates.normalized)).count, "no heading repeats")
        let topicB = sections.first { $0["heading"] as? String == "Topic B" }?["body"] as? String ?? ""
        let lines = topicB.components(separatedBy: "\n")
        XCTAssertEqual(Set(lines), ["fact b1", "fact b2", "decision b"])
        XCTAssertLessThan(lines.firstIndex(of: "fact b2")!, lines.firstIndex(of: "decision b")!, "facts lead their section")
        XCTAssertFalse(sections.contains { ($0["body"] as? String)?.contains("commitment") == true }, "commitments are listed elsewhere")
    }

    func testHeadingsThatReadTheSameShareOneSection() {
        let sections = MirrorDocument.topicSections([
            (kind: "fact", topic: "Key Points", text: "one"),
            (kind: "fact", topic: nil, text: "two")
        ])
        XCTAssertEqual(sections.count, 1)
    }
}
