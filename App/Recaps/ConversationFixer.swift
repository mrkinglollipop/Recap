import SwiftUI

/// PT1b: one toast at a time, bottom centre above the scrubber or tab bar, with Undo for reversible fixes.
struct FixToast: Identifiable {
    let id = UUID()
    let title: String
    var detail: String?
    /// "waveform.badge.checkmark" style mark for voice toasts; nil for plain ones.
    var symbol: String?
    var undo: (@MainActor () async -> Void)?
}

@MainActor
final class FixToasts: ObservableObject {
    static let shared = FixToasts()
    @Published private(set) var current: FixToast?
    private var dismissal: Task<Void, Never>?
    /// Long enough to reach Undo (6–8 s); a toast without an action leaves sooner.
    func show(_ toast: FixToast, seconds lifetime: Double? = nil) {
        current = toast
        dismissal?.cancel()
        let id = toast.id, seconds: Double = lifetime ?? (toast.undo == nil ? 4 : 8)
        UIAccessibility.post(notification: .announcement, argument: [toast.title, toast.detail].compactMap { $0 }.joined(separator: ". "))
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, self?.current?.id == id else { return }
            self?.current = nil
        }
    }
    func update(_ id: UUID, detail: String?) {
        guard current?.id == id else { return }
        current?.detail = detail
    }
    func dismiss() { dismissal?.cancel(); current = nil }
    func runUndo() {
        guard let undo = current?.undo else { return }
        dismiss()
        Task { await undo() }
    }
}

struct UndoToastView: View {
    let toast: FixToast
    let onUndo: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var undoTaps = 0
    var body: some View {
        // At accessibility sizes the words need the full width: stack Undo under them and drop the icon.
        let stacked = typeSize.isAccessibilitySize
        let shape = RoundedRectangle(cornerRadius: stacked ? 22 : 28, style: .continuous)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                if let symbol = toast.symbol, !stacked {
                    Image(systemName: symbol).font(.title3).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(toast.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    if let detail = toast.detail { Text(detail).font(.footnote).foregroundStyle(.recapQuiet) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if toast.undo != nil {
                Button { undoTaps += 1; onUndo() } label: {
                    Text("Undo").font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor).lineLimit(1).fixedSize()
                        .padding(.horizontal, 16).frame(minHeight: 44)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule()).contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityIdentifier("toast.undo")
            }
        }.padding(.leading, 18).padding(.trailing, stacked ? 18 : 8).padding(.vertical, stacked ? 14 : 6).frame(minHeight: 56)
            .glassEffect(.regular, in: shape)
            .accessibilityElement(children: .contain)
            .sensoryFeedback(.impact(weight: .light), trigger: undoTaps)
    }
}

/// Shows the shared toast at the bottom of whatever it is attached to.
struct FixToastHost: ViewModifier {
    @ObservedObject var toasts: FixToasts
    var bottomPadding: CGFloat = 12
    /// Off where another host on screen shows the same toasts (Home: the detail column unfolded, the whole stack folded).
    var enabled = true
    var identifier: String? = nil
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if enabled, let toast = toasts.current {
                toastView(toast)
                    .padding(.horizontal, 16).padding(.bottom, bottomPadding)
                    .frame(maxWidth: 520)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }.animation(.snappy, value: toasts.current?.id)
    }
    @ViewBuilder private func toastView(_ toast: FixToast) -> some View {
        let view = UndoToastView(toast: toast) { toasts.runUndo() }
        if let identifier { view.accessibilityIdentifier(identifier) } else { view }
    }
}

/// VCE1: the same toast in a strip below a list (`safeAreaInset`), so it never covers rows.
struct FixToastInset: ViewModifier {
    @ObservedObject var toasts: FixToasts
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if let toast = toasts.current {
                // At AX5 the strip grows but stops at AX2 type, so the list keeps most of the screen.
                UndoToastView(toast: toast) { toasts.runUndo() }
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .frame(maxWidth: 520)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }.animation(.snappy, value: toasts.current?.id)
    }
}

/// The owner's conversation fixes (CS1 operations plus PT1b's combine-any), each followed by a toast with Undo.
@MainActor
final class ConversationFixer: ObservableObject {
    struct Actions {
        var combine: (Int64, Int64) async throws -> ConversationOperations.UndoToken
        var separate: (Int64, Int64) async throws -> ConversationOperations.UndoToken
        var markNotConversation: (Int64, Bool) async throws -> ConversationOperations.UndoToken
        var undo: (ConversationOperations.UndoToken) async throws -> Void
        var joins: (Int64, Int64) async throws -> [ConversationOperations.Join]
        var labelReason: ((Int64, ConversationLearning.Reason) async throws -> ConversationOperations.UndoToken)? = nil
        /// Small additions A: the owner's title (`ConversationRename`). Returns its Undo, or nil when nothing changed.
        var rename: ((Int64, String) async throws -> (() async throws -> Void)?)? = nil
        /// SEP3: several cuts in one conversation row at once: one rebuild, so each part's recap is written once.
        var separateAll: ((Int64, [Int64]) async throws -> [ConversationOperations.UndoToken])? = nil
        /// SEP3: one Undo for operations made together; the conversations are rebuilt once.
        var undoAll: (([ConversationOperations.UndoToken]) async throws -> Void)? = nil
    }
    static let shared = ConversationFixer(actions: .live, toasts: .shared)
    let actions: Actions
    let toasts: FixToasts
    var setBookmark: (Int64, Bool) async throws -> Void = { id, value in try await TranscriptsModel.shared.setBookmark(id, value) }
    var setImportance: (Int64, String?) async throws -> String? = { id, value in try await TranscriptsModel.shared.setImportance(id, value) }
    @Published private(set) var working = false
    init(actions: Actions, toasts: FixToasts) { self.actions = actions; self.toasts = toasts }

    func bookmark(_ conversation: RecapConversation) async {
        // TDY1: a folded ongoing talk's bookmark is every part's.
        let ids = conversation.rowIDs
        guard !working, !ids.isEmpty else { return }
        working = true; defer { working = false }
        do {
            for id in ids { try await setBookmark(id, !conversation.bookmarked) }
            toasts.show(FixToast(title: conversation.bookmarked ? "Bookmark removed" : "Bookmarked"))
        } catch { toasts.show(FixToast(title: "Couldn’t update bookmark")) }
    }
    /// IMP1: the owner's importance mark from the hold menu. Choosing the mark it already has clears it. Every part of
    /// a folded ongoing talk gets the same mark; Undo puts each part's own mark back.
    func setImportance(_ conversation: RecapConversation, _ mark: String) async {
        let ids = conversation.rowIDs
        guard !working, !ids.isEmpty else { return }
        let value: String? = conversation.ownerSignal == mark ? nil : mark
        working = true; defer { working = false }
        do {
            var previous: [(Int64, String?)] = []
            for id in ids {
                let old = try await setImportance(id, value)
                previous.append((id, old))
            }
            let title: String
            switch value {
            case ConversationImportance.matters?: title = "Marked as Matters"
            case ConversationImportance.noise?: title = "Marked Not Important"
            default: title = "Mark removed"
            }
            let toasts = toasts, setImportance = setImportance
            toasts.show(FixToast(title: title, undo: {
                do { for (id, mark) in previous { _ = try await setImportance(id, mark) } }
                catch { toasts.show(FixToast(title: "Couldn’t undo")) }
            }))
        } catch { toasts.show(FixToast(title: "Couldn’t update importance")) }
    }
    /// Rename: the recap's ⋯ menu and Home's hold menu offer it once a recap is written. A folded ongoing talk
    /// has no one recap to rename until its parts settle.
    func canRename(_ conversation: RecapConversation) -> Bool {
        actions.rename != nil && conversation.conversationID != nil && conversation.hasFinalRecap
            && conversation.foldedConversationIDs.count < 2
    }
    /// The owner's title, held across every rewrite, with Undo in the toast. An unchanged title does nothing.
    func rename(_ conversation: RecapConversation, to title: String) async {
        guard canRename(conversation), let id = conversation.conversationID, let rename = actions.rename,
              ConversationRename.cleaned(title) != nil else { return }
        working = true; defer { working = false }
        do {
            guard let undo = try await rename(id, title) else { return }
            let toasts = toasts
            toasts.show(FixToast(title: "Renamed", undo: {
                do { try await undo() } catch { toasts.show(FixToast(title: "Couldn’t undo")) }
            }))
        } catch {
            toasts.show(FixToast(title: "Couldn’t rename"))
        }
    }
    /// FIXL1: the recap-line editor; nil in previews and tests with no store.
    var lineEditor: () -> RecapLineEdit? = { (try? RecapStorage.shared.get().database).map(RecapLineEdit.init) }
    var reloadAfterEdit: @MainActor () -> Void = { Actions.refreshAfterEdit() }
    /// FIXL1: the owner's wording for a recap line, held across every rewrite, with Undo in the toast.
    /// Returns false when it could not be saved (the sheet stays open).
    @discardableResult
    func editLine(_ uid: String, to text: String, fixing fix: RecapLineEdit.TranscriptFix?) async -> Bool {
        guard let editor = lineEditor() else { return false }
        do {
            guard let receipt = try await editor.edit(uid, to: text, fixing: fix) else { return true }
            reloadAfterEdit()
            showLineUndo(fix == nil ? "Line fixed" : "Line fixed · transcript too", receipt, editor)
            return true
        } catch {
            toasts.show(FixToast(title: "Couldn’t save this line"))
            return false
        }
    }
    /// FIXL1: takes a line out of the recap at once; Undo brings it back. A rewrite never adds it again.
    func removeLine(_ uid: String) async {
        guard let editor = lineEditor() else { return }
        do {
            let receipt = try await editor.remove(uid)
            reloadAfterEdit()
            showLineUndo("Removed from recap", receipt, editor)
        } catch {
            toasts.show(FixToast(title: "Couldn’t remove this line"))
        }
    }
    /// FIXL1: the owner's summary at the top, kept across rewrites like a renamed title.
    @discardableResult
    func editSummary(_ conversationID: Int64, to text: String) async -> Bool {
        guard let editor = lineEditor() else { return false }
        do {
            guard let receipt = try await editor.editSummary(conversationID, to: text) else { return true }
            reloadAfterEdit()
            showLineUndo("Summary fixed", receipt, editor)
            return true
        } catch {
            toasts.show(FixToast(title: "Couldn’t save the summary"))
            return false
        }
    }
    private func showLineUndo(_ title: String, _ receipt: RecapLineEdit.Receipt, _ editor: RecapLineEdit) {
        let toasts = toasts, reload = reloadAfterEdit
        toasts.show(FixToast(title: title, undo: {
            do { try await editor.undo(receipt); reload() } catch { toasts.show(FixToast(title: "Couldn’t undo")) }
        }))
    }
    /// Combine with… and drag: any two pendant conversations.
    func combine(_ conversation: RecapConversation, with other: RecapConversation) async {
        // TDY1: a folded talk joins through its part next to the other conversation.
        let after = other.startMilliseconds >= conversation.startMilliseconds
        guard let a = after ? conversation.rowIDs.last : conversation.rowIDs.first,
              let b = after ? other.rowIDs.first : other.rowIDs.last else { return }
        await run("Combined", failure: "Couldn’t combine") { try await self.actions.combine(a, b) }
    }
    /// Select's Combine: several conversations in one combine over the span from the earliest to the latest, so the
    /// merged conversation is rebuilt once and its recap written once (combining them two at a time would rebuild and
    /// write a recap after each step). As with Combine with…, everything between them joins too.
    func combine(_ conversations: [RecapConversation]) async {
        let sorted = conversations.sorted { $0.startMilliseconds < $1.startMilliseconds }
        guard sorted.count > 1, let a = sorted.first?.rowIDs.first, let b = sorted.last?.rowIDs.last, a != b else { return }
        await run("Combined", failure: "Couldn’t combine") { try await self.actions.combine(a, b) }
    }
    /// Separate at the line that starts the next conversation.
    func separate(_ conversation: RecapConversation, at line: TranscriptChunk) async {
        await separate(conversation, atTime: Int64((line.start * 1000).rounded()))
    }
    /// Separate where the next conversation starts: a line's start, or a tapped sentence's first word (wall ms).
    func separate(_ conversation: RecapConversation, atTime time: Int64) async {
        guard let id = conversation.rowID(at: time) else { return }
        await run("Separated in two", failure: "Couldn’t separate") { try await self.actions.separate(id, time) }
    }
    /// SEP3: apply all cuts in one operation, with one toast and one Undo.
    func separate(_ conversation: RecapConversation, at lines: [TranscriptChunk]) async {
        let times = Array(Set(lines.map { Int64(($0.start * 1000).rounded()) })).sorted()
        guard times.count > 1 else {
            if let time = times.first { await separate(conversation, atTime: time) }
            return
        }
        // A folded ongoing talk can hold several rows; each row's cuts go together, the latest row first.
        var groups: [Int64: [Int64]] = [:]
        for time in times {
            guard let id = conversation.rowID(at: time) else { return }
            groups[id, default: []].append(time)
        }
        let ordered = groups.sorted { ($0.value.first ?? 0) > ($1.value.first ?? 0) }
        let actions = actions
        await runAll("Separated into \(times.count + 1)", failure: "Couldn’t separate", together: true) {
            var tokens: [ConversationOperations.UndoToken] = []
            do {
                for (id, points) in ordered {
                    if let separateAll = actions.separateAll {
                        let made = try await separateAll(id, points)
                        tokens.append(contentsOf: made)
                    } else {
                        for point in points.reversed() { try await tokens.append(actions.separate(id, point)) }
                    }
                }
            } catch {
                // All or nothing: a row already cut is put back before the failure shows.
                if !tokens.isEmpty { try? await Self.undo(tokens, actions: actions) }
                throw error
            }
            return tokens
        }
    }
    private static func undo(_ tokens: [ConversationOperations.UndoToken], actions: Actions) async throws {
        if let undoAll = actions.undoAll { try await undoAll(tokens) }
        else { for token in tokens.reversed() { try await actions.undo(token) } }
    }
    func markNotConversation(_ conversation: RecapConversation, _ value: Bool = true, reason: ConversationLearning.Reason = .other) async {
        // TDY1: hiding a folded ongoing talk hides every part, and its Undo restores them all.
        let ids = conversation.rowIDs
        guard !ids.isEmpty else { return }
        await runAll(value ? "Hidden from Recaps" : "Back in Recaps", detail: value ? "Audio stays" : nil, failure: "Try again.") {
            var tokens: [ConversationOperations.UndoToken] = []
            for id in ids {
                if value, let label = self.actions.labelReason { try await tokens.append(label(id, reason)) }
                else { try await tokens.append(self.actions.markNotConversation(id, value)) }
            }
            return tokens
        }
    }
    /// TRV1: "Show in Recaps" from a Things to Remember line whose source is a hidden conversation row.
    func showInRecaps(conversationID id: Int64) async {
        await run("Back in Recaps", failure: "Try again.") { try await self.actions.markNotConversation(id, false) }
    }
    func separateAgain(_ join: ConversationOperations.Join) async {
        working = true; defer { working = false }
        do {
            try await actions.undo(join.token)
            toasts.show(FixToast(title: "Separated again"))
        } catch { toasts.show(FixToast(title: "Couldn’t separate")) }
    }
    func joins(of conversation: RecapConversation) async -> [ConversationOperations.Join] {
        guard conversation.conversationID != nil else { return [] }
        return (try? await actions.joins(conversation.startMilliseconds, conversation.endMilliseconds)) ?? []
    }
    private func run(_ title: String, detail: String? = nil, failure: String,
                     _ operation: @escaping () async throws -> ConversationOperations.UndoToken) async {
        await runAll(title, detail: detail, failure: failure) { try await [operation()] }
    }
    /// One toast and one Undo for operations on several rows; Undo reverses them newest first, or, made `together`,
    /// all in one step (SEP3).
    private func runAll(_ title: String, detail: String? = nil, failure: String, together: Bool = false,
                        _ operation: @escaping () async throws -> [ConversationOperations.UndoToken]) async {
        working = true; defer { working = false }
        do {
            let tokens = try await operation()
            let actions = actions, toasts = toasts
            toasts.show(FixToast(title: title, detail: detail, undo: {
                do {
                    if together { try await Self.undo(tokens, actions: actions) }
                    else { for token in tokens.reversed() { try await actions.undo(token) } }
                } catch { toasts.show(FixToast(title: "Couldn’t undo")) }
            }))
        } catch {
            toasts.show(FixToast(title: failure))
        }
    }
}

extension ConversationFixer.Actions {
    @MainActor static var live: Self {
        let model = TranscriptsModel.shared
        return Self(combine: { try await model.combineAny($0, $1) },
                    separate: { try await model.separate($0, atTime: $1) },
                    markNotConversation: { try await model.markNotConversation($0, $1) },
                    undo: { try await model.undo($0) },
                    joins: { try await model.joins(start: $0, end: $1) },
                    labelReason: { try await model.markNotConversation($0, reason: $1) },
                    rename: { id, title in
                        let renamer = try ConversationRename(database: RecapStorage.shared.get().database)
                        guard let receipt = try await renamer.rename(id, to: title) else { return nil }
                        await Self.refresh(model)
                        return {
                            try await renamer.undo(receipt)
                            await Self.refresh(model)
                        }
                    },
                    separateAll: { try await model.separate($0, atTimes: $1) },
                    undoAll: { try await model.undo($0) })
    }
    /// FIXL1: an edited or removed recap line shows on the open recap, Home and Today at once.
    @MainActor static func refreshAfterEdit() { refresh(TranscriptsModel.shared) }
    /// The same refresh a bookmark change makes: Home's rows and the open recap read the new title.
    @MainActor private static func refresh(_ model: TranscriptsModel) {
        model.reloadRecaps()
        NotificationCenter.default.post(name: TranscriptsModel.didDrain, object: nil)
    }
}
