#if DEBUG
import SwiftUI

/// Isolated sample for native row/context/detail interaction tests, like RecapDeletionSample.
/// No storage, account, capture or provider runtime is started.
struct NotConversationSample: View {
    @StateObject private var model = Model()
    @MainActor final class Model: ObservableObject {
        @Published var hidden = false
        @Published var reason: ConversationLearning.Reason?
        /// Small additions A: Rename in the hold menu and ⋯, with Undo.
        @Published var title = "A discussion to keep"
        /// `-NC1CombinePair`: a second card to combine with the first; combining folds it in, Undo brings it back.
        @Published var combined = false
        let pair = ProcessInfo.processInfo.arguments.contains("-NC1CombinePair")
        var history: [(Bool, ConversationLearning.Reason?)] = []
        lazy var fixer = ConversationFixer(actions: .init(combine: { [weak self] _, _ in self?.combined = true; return .init(id: -1) }, separate: { _, _ in .init(id: 0) },
            markNotConversation: { [weak self] _, value in
                guard let self else { return .init(id: 0) }
                self.history.append((self.hidden, self.reason)); self.hidden = value
                return .init(id: Int64(self.history.count))
            }, undo: { [weak self] token in
                guard let self else { return }
                if token.id == -1 { self.combined = false; return }
                guard let old = self.history.popLast() else { return }
                self.hidden = old.0; self.reason = old.1
            }, joins: { _, _ in [] }, labelReason: { [weak self] _, reason in
                guard let self else { return .init(id: 0) }
                self.history.append((self.hidden, self.reason)); self.reason = reason; self.hidden = true
                return .init(id: Int64(self.history.count))
            }, rename: { [weak self] _, title in
                guard let self, let clean = ConversationRename.cleaned(title), clean != self.title else { return nil }
                let old = self.title
                self.title = clean
                return { [weak self] in self?.title = old }
            }), toasts: FixToasts())
        var conversation: RecapConversation {
            let start = Calendar.current.startOfDay(for: .now).timeIntervalSince1970 + 12 * 3600
            let line = TranscriptChunk(id: 1, segmentID: 1, start: start, end: start + 60,
                                       text: "We agreed to keep the discussion and the next steps.", audioPath: "")
            return RecapConversation(id: "nc1-sample", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 60) * 1000),
                                     lines: [line], conversationID: 1, aiTitle: title, aiGist: "The next steps are agreed.",
                                     isAmbient: hidden, hiddenReason: hidden ? reason?.rawValue : nil)
        }
        var second: RecapConversation {
            let start = Calendar.current.startOfDay(for: .now).timeIntervalSince1970 + 10 * 3600
            let line = TranscriptChunk(id: 2, segmentID: 2, start: start, end: start + 60,
                                       text: "We picked the venue and the date.", audioPath: "")
            return RecapConversation(id: "nc1-sample-2", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 60) * 1000),
                                     lines: [line], conversationID: 2, aiTitle: "Planning the trip", aiGist: "The venue and date are set.")
        }
        var conversations: [RecapConversation] { pair && !combined ? [conversation, second] : [conversation] }
    }
    var body: some View {
        // HOM3: a hidden conversation leaves Home for the Hidden list.
        RecapsList(conversations: model.conversations, updatedAt: nil, playback: nil, sample: true,
                   fixer: model.fixer, hiddenCount: model.hidden ? 1 : 0)
    }
}
#endif
