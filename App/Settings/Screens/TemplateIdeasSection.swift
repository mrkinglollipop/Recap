import SwiftUI

/// TIDEA: the Templates screen's Ideas. Worked out on the phone each time the screen opens (no AI, no background work).
@MainActor final class TemplateIdeasModel: ObservableObject {
    @Published private(set) var items: [TemplateIdea] = []
    let database: RecapDatabase?
    let defaults: AccountSettings
    let drafter: TemplateIdeaDrafter?
    private var task: Task<Void, Never>?
    /// `items` shows fixed ideas (render tests); a model without a database never refreshes them.
    init(database: RecapDatabase?, defaults: AccountSettings = .standard, drafter: TemplateIdeaDrafter? = nil, items: [TemplateIdea] = []) {
        self.database = database; self.defaults = defaults; self.items = items
        self.drafter = drafter ?? database.map { db in
            let personal = CloudTopicSummaryClient(defaults: defaults)
            return TemplateIdeaDrafter(database: db, defaults: defaults,
                                       client: HostedSummaryRouter.wrap(personal, database: db, defaults: defaults))
        }
    }
    convenience init() { self.init(database: try? RecapStorage.shared.get().database) }

    func refresh(rules: [RecordingRule], templates: [RecapTemplate]) {
        guard let database else { return }
        let dismissed = TemplateIdeas.dismissed(defaults)
        task?.cancel()
        task = Task { [weak self] in
            let samples = await Task.detached(priority: .utility) { (try? database.queue.read { try TemplateIdeas.samples($0) }) ?? [] }.value
            guard !Task.isCancelled else { return }
            let found = TemplateIdeas.find(samples, rules: rules, templates: templates, dismissed: dismissed)
            if self?.items != found { self?.items = found }
        }
    }
    func dismiss(_ idea: TemplateIdea) {
        TemplateIdeas.dismiss(idea.key, defaults: defaults)
        withAnimation { items.removeAll { $0.key == idea.key } }
    }
}

enum TemplateIdeaRow {
    /// The same tints the rule tiles use for these triggers.
    static func tint(_ idea: TemplateIdea) -> Color { color(idea).color }
    /// Also the icon colour a template made from the idea starts with.
    static func color(_ idea: TemplateIdea) -> RoutineColor {
        switch idea.anchor {
        case .calendar: return .red
        case .place: return .blue
        case .people: return .orange
        }
    }
}

/// Opens a tapped idea: a moment of "Drafting…" while the headings are written (when cloud AI may be used), then the usual
/// template editor, filled in, with the rule offer. Cancel at any point saves nothing.
struct TemplateIdeaSheet: View {
    let idea: TemplateIdea
    @ObservedObject var model: RecapTemplatesModel
    let drafter: TemplateIdeaDrafter?
    @State private var draft: TemplateIdeaDraft?
    @State private var drafting = true
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Group {
            if drafting {
                ProgressView("Drafting…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
                    .navigationTitle("New Template").navigationBarTitleDisplayMode(.inline)
            } else {
                let filled = draft ?? TemplateIdeaDraft(name: idea.suggestedName, headings: [], context: idea.suggestedContext)
                // The name is always the one the idea's row showed; the draft only fills in what it is for and the sections.
                TemplateEditorScreen(template: RecapTemplate(uid: "", name: "", outline: "", role: nil), model: model,
                                     draft: filled.outline, isNew: true, nameDraft: idea.suggestedName, idea: idea, drafter: drafter)
            }
        }
        .task {
            if let drafter { draft = await drafter.draft(idea) }
            drafting = false
        }
    }
}
