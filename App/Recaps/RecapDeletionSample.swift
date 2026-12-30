#if DEBUG
import SwiftUI

/// An isolated, in-memory sample for the native Delete interaction test. No live storage or provider.
struct RecapDeletionSample: View {
    @State private var cards: [RecapConversation] = Self.cards()
    private static func cards() -> [RecapConversation] {
        let start = Calendar.current.startOfDay(for: .now).timeIntervalSince1970 + 9 * 3600
        let words = ["Cedar boards arrive Friday.", "Send Dan the footing photos.", "Keep the stairs five feet wide."]
        let lines = words.enumerated().map { index, text in
            TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: start + Double(index * 10),
                            end: start + Double(index * 10 + 5), text: text, audioPath: "")
        }
        return [RecapConversation(id: "dl1-deck", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 30) * 1000), lines: lines, aiTitle: "Deck plans"),
                RecapConversation(id: "dl1-garden", startMilliseconds: Int64((start - 600) * 1000), endMilliseconds: Int64((start - 300) * 1000),
                                  lines: [.init(id: 4, segmentID: 2, start: start - 600, end: start - 300, text: "Plant the herbs Saturday.", audioPath: "")], aiTitle: "Garden plans")]
    }
    var body: some View {
        RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true, onDelete: { card, ranges in
            guard let ranges else { cards.removeAll { $0.id == card.id }; return }
            let remaining = card.lines.filter { line in
                !ranges.contains { $0.segmentID == line.segmentID && Double($0.start) < line.end * 1000 && line.start * 1000 < Double($0.end) }
            }
            if remaining.isEmpty { cards.removeAll { $0.id == card.id } }
            else if let index = cards.firstIndex(where: { $0.id == card.id }) {
                cards[index] = RecapConversation(id: card.id, startMilliseconds: card.startMilliseconds,
                                                endMilliseconds: card.endMilliseconds, lines: remaining, aiTitle: card.aiTitle)
            }
        })
    }
}
#endif
