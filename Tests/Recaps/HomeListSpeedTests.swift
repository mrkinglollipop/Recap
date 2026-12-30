import XCTest
@testable import Recap

/// Home rows must not hang the main thread by building formatters and scanning every stored segment for each row.
/// The faster paths produce the same results.
final class HomeListSpeedTests: XCTestCase {
    // MARK: The old code, kept here as the reference.

    private func oldMatching(_ items: [SegmentTranscriptionProgress], _ conversation: RecapConversation) -> [SegmentTranscriptionProgress] {
        items.filter { item in
            if let id = conversation.importID { return item.importID == id }
            return item.importID == nil && item.start < conversation.endMilliseconds && item.end > conversation.startMilliseconds
        }
    }
    private func oldBlockedReason(_ items: [SegmentTranscriptionProgress], _ conversation: RecapConversation) -> String? {
        let matching = oldMatching(items, conversation)
        guard !matching.contains(where: \.pending) else { return nil }
        return matching.lazy.compactMap(\.blocked).first
    }
    private func oldProgressCard(_ card: RecapConversation, _ items: [SegmentTranscriptionProgress]) -> RecapConversation {
        guard let tail = items.filter({ HomeTranscription.continues(card, $0) }).map(\.end).max(), tail > card.endMilliseconds else { return card }
        var widened = RecapConversation(id: card.id, startMilliseconds: card.startMilliseconds, endMilliseconds: tail, lines: card.lines,
                                        conversationID: card.conversationID)
        widened.isOpen = card.isOpen
        return widened
    }
    private func oldProgress(_ items: [SegmentTranscriptionProgress], _ conversation: RecapConversation) -> TranscriptionProgress? {
        let matching = oldMatching(items, conversation)
        let values = matching.map { item in
            conversation.importID != nil ? item.progress : item.progress(start: conversation.startMilliseconds, end: conversation.endMilliseconds)
        }
        guard matching.contains(where: \.pending), values.contains(where: { $0.completed < $0.total }) else { return nil }
        var combined = TranscriptionProgress.combined(values)
        if combined?.remainingSeconds == nil, let rate = items.first(where: { $0.queueRate != nil })?.queueRate, rate > 0 {
            let ahead = items.filter { $0.pending && $0.start < conversation.endMilliseconds }
                .reduce(0.0) { $0 + Swift.max(0, $1.progress.total - $1.progress.completed) }
            if ahead > 0 { combined?.remainingSeconds = ahead / rate }
        }
        return combined
    }

    // MARK: Seeded random data.

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }
    private func items(_ rng: inout Seeded) -> [SegmentTranscriptionProgress] {
        (0..<60).map { index in
            let start = Int64.random(in: 0...7_200_000, using: &rng)
            let end = start + Int64.random(in: 1_000...900_000, using: &rng)
            let total = Double(Int.random(in: 1...100, using: &rng))
            let completed = Bool.random(using: &rng) ? total : Double(Int.random(in: 0...Int(total), using: &rng))
            let importID: Int64? = Int.random(in: 0..<5, using: &rng) == 0 ? Int64.random(in: 1...3, using: &rng) : nil
            var item = SegmentTranscriptionProgress(segmentID: Int64(index), importID: importID,
                                                    start: start, end: end, progress: TranscriptionProgress(completed: completed, total: total),
                                                    pending: Bool.random(using: &rng))
            if Int.random(in: 0..<3, using: &rng) == 0 { item.blocked = "Waiting \(index)" }
            if index > 0, Bool.random(using: &rng) { item.queueRate = 2 }
            return item
        }
    }
    private func cards(_ rng: inout Seeded) -> [RecapConversation] {
        (0..<40).map { index in
            let start = Int64.random(in: 0...7_200_000, using: &rng)
            var card = RecapConversation(id: "c\(index)", startMilliseconds: start, endMilliseconds: start + Int64.random(in: 0...1_800_000, using: &rng),
                                         lines: [], conversationID: Int64(index))
            if Int.random(in: 0..<5, using: &rng) == 0 { card.importID = Int64.random(in: 1...3, using: &rng) }
            card.isOpen = Bool.random(using: &rng)
            if Bool.random(using: &rng) { card.aiTitle = "Standup"; card.aiGist = "Short standup." }
            return card
        }
    }

    /// Catches a faster lookup that gives a different ring, wait line or widened card than the old one did.
    func testFastLookupsMatchTheOldCode() {
        var rng = Seeded(state: 1209)
        for _ in 0..<40 {
            let items = items(&rng)
            for card in cards(&rng) {
                XCTAssertEqual(items.blockedReason(for: card), oldBlockedReason(items, card))
                XCTAssertEqual(items.progress(for: card), oldProgress(items, card))
                let widened = HomeTranscription.progressCard(card, items), old = oldProgressCard(card, items)
                XCTAssertEqual(widened.endMilliseconds, old.endMilliseconds)
                XCTAssertEqual(widened.id, old.id)
                XCTAssertEqual(widened.isOpen, old.isOpen)
            }
        }
    }

    /// Catches a shared formatter that formats differently from a fresh one set up the same way.
    func testSharedFormattersMatchFreshOnes() {
        let date = Date(timeIntervalSince1970: 1_796_850_000)
        for identifier in ["en_US", "de_DE", "ja_JP"] {
            for zone in ["America/New_York", "Asia/Tokyo"] {
                var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: zone)!
                let locale = Locale(identifier: identifier)
                for template in ["EEEE", "MMMd", "EEEEMMMd", "MMMdy"] {
                    let fresh = DateFormatter(); fresh.calendar = calendar; fresh.timeZone = calendar.timeZone; fresh.locale = locale
                    fresh.setLocalizedDateFormatFromTemplate(template)
                    XCTAssertEqual(CachedFormatters.date(template: template, calendar: calendar, locale: locale).string(from: date), fresh.string(from: date))
                }
            }
        }
        let fresh = DateIntervalFormatter(); fresh.dateTemplate = "hm"
        XCTAssertEqual(CachedFormatters.interval(template: "hm").string(from: date, to: date.addingTimeInterval(1_800)),
                       fresh.string(from: date, to: date.addingTimeInterval(1_800)))
        XCTAssertTrue(CachedFormatters.interval(template: "hm") === CachedFormatters.interval(template: "hm"), "one formatter, reused")
    }
}
