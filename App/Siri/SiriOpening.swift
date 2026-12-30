import AppIntents
import SwiftUI

/// Retains a cold-launch request until Home's cards arrive. Stored rows match by conversation id;
/// cards awaiting the builder retain the existing span reconciliation.
@MainActor
final class SiriOpening: ObservableObject {
    enum Destination {
        case conversation(ConversationEntity)
        case playMoment(Int64)
        case playConversation(ConversationEntity)
        case day(String)
        case person(Int64)
        case topic(Int64)
        case screen(RecapScreen)
    }
    static let shared = SiriOpening()
    @Published private(set) var request = 0
    private(set) var tab = 0
    private(set) var destination: Destination?
    private(set) var line: RollupStore.Anchor?
    func open(_ destination: Destination, at line: RollupStore.Anchor? = nil) {
        switch destination {
        case .person: tab = 1
        case .topic: tab = 2
        case .screen(let screen): tab = screen.tab
        default: tab = 0
        }
        self.destination = destination; self.line = line; request += 1
    }
    func consumed() { destination = nil; line = nil }
    struct PlaybackTarget {
        let conversation: RecapConversation
        let focus: RecapLineFocus?
        let offset: TimeInterval
    }
    nonisolated static func moment(start: Int64, in cards: [RecapConversation]) -> PlaybackTarget? {
        // No segment identity: Home matches the instant, then the line matches by its start alone (R1).
        let focus = RecapLineFocus(segmentID: nil, startMilliseconds: start)
        guard let card = SearchOpening.conversation(segmentID: nil, startMilliseconds: start, importUID: nil, in: cards),
              let id = SearchOpening.focusedLine(in: card.lines, focus: focus),
              let line = card.lines.first(where: { $0.id == id }) else { return nil }
        return PlaybackTarget(conversation: card, focus: focus, offset: line.start - card.start.timeIntervalSince1970)
    }
    nonisolated static func playback(_ entity: ConversationEntity, in cards: [RecapConversation]) -> PlaybackTarget? {
        guard let card = conversation(entity, in: cards) else { return nil }
        return PlaybackTarget(conversation: card, focus: nil, offset: 0)
    }
    nonisolated static func conversation(_ entity: ConversationEntity, in cards: [RecapConversation]) -> RecapConversation? {
        if let id = Int64(entity.id), let card = cards.first(where: { $0.rowIDs.contains(id) }) { return card }
        if let uid = entity.importUID {
            return RecapSelection.reconcile(id: "import-" + uid, span: nil, in: cards)
        }
        return RecapSelection.reconcile(id: "siri-conversation", span: .init(start: entity.startMs, end: entity.endMs), in: cards.filter { $0.conversationID == nil })
    }
    nonisolated static func screenEntity(for card: RecapConversation, in cards: [RecapConversation], entities: [ConversationEntity]) -> ConversationEntity? {
        if let id = card.conversationID { return entities.first { Int64($0.id) == id } }
        let matches = entities.filter { conversation($0, in: cards)?.id == card.id }
        return matches.count == 1 ? matches.first : nil
    }

}

/// A stored row's identity, or a unique span match while Home is still awaiting the builder.
struct SiriConversationScreen: ViewModifier {
    let conversation: RecapConversation
    let conversations: [RecapConversation]
    @State private var entity: ConversationEntity?
    func body(content: Content) -> some View {
        content.appEntityIdentifier(entity.map { EntityIdentifier(for: $0) })
            .userActivity(RecapIdentity.id("conversation"), element: entity) { entity, activity in
                activity.title = entity.title
                activity.appEntityIdentifier = EntityIdentifier(for: entity)
            }
            .task(id: "\(conversation.id)-\(conversation.conversationID.map(String.init) ?? "pending")-\(conversation.startMilliseconds)-\(conversation.endMilliseconds)") {
                entity = nil
                let card = conversation
                let value = await Task.detached {
                    guard let storage = try? RecapStorage.shared.get(),
                          let entities = try? SiriEntityStore(database: storage.database).conversations() else { return nil as ConversationEntity? }
                    return SiriOpening.screenEntity(for: card, in: conversations, entities: entities)
                }.value
                if !Task.isCancelled { entity = value }
            }
    }
}
