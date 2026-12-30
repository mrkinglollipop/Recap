import SwiftUI

/// TPL-A: Settings › Templates. The two permanent defaults; edits apply to future recaps only.
@MainActor final class RecapTemplatesModel: ObservableObject {
    let store: RecapTemplateStore?
    let rules: RecordingRuleStore
    @Published private(set) var templates: [RecapTemplate] = []
    @Published private(set) var writeDefault: RecapTemplate? = nil
    /// Template icons by uid (`TemplateLooks`).
    @Published private(set) var looks: [String: IconLook] = [:]
    let settings: AccountSettings
    init(store: RecapTemplateStore?, rules: RecordingRuleStore = .shared, settings: AccountSettings = .standard) {
        self.store = store; self.rules = rules; self.settings = settings; load()
    }
    convenience init() {
        self.init(store: (try? RecapStorage.shared.get().database).map { RecapTemplateStore(database: $0) })
    }
    func load() {
        templates = (try? store?.all()) ?? []
        writeDefault = try? store?.writeDefault()
        looks = TemplateLooks.all(settings)
    }
    func look(_ template: RecapTemplate) -> IconLook { TemplateLooks.look(template, in: looks) }
    func setLook(_ look: IconLook?, for uid: String) {
        TemplateLooks.set(look, for: uid, in: settings)
        looks = TemplateLooks.all(settings)
    }
    /// Removes template pictures no template uses (replaced, deleted, or made and then cancelled).
    func sweepPictures() {
        let live = Set(templates.map(\.uid))
        PictureStore.templates.sweep(keeping: Set(looks.filter { live.contains($0.key) }.values.compactMap(\.image)))
    }
    func setDefault(_ template: RecapTemplate?) throws { try store?.setWriteDefault(template?.uid); load() }
    func move(from: IndexSet, to: Int) { try? store?.moveNamed(fromOffsets: from, toOffset: to); load() }
    func duplicate(_ template: RecapTemplate) throws -> RecapTemplate {
        guard let store else { throw RecapTemplateStore.StoreError.missing }
        let copy = try store.duplicate(template); load(); return copy
    }
    /// Returns the template as saved (a new one has its new uid).
    @discardableResult func save(template: RecapTemplate, name: String, outline: String, isNew: Bool) throws -> RecapTemplate {
        guard let store else { throw RecapTemplateStore.StoreError.missing }
        var saved = template
        if isNew { saved = try store.create(name: name, outline: outline) }
        else { try store.save(uid: template.uid, name: name, outline: outline); saved.name = name; saved.outline = outline }
        load()
        return saved
    }
    func delete(_ template: RecapTemplate) throws {
        guard let store else { throw RecapTemplateStore.StoreError.missing }
        try store.delete(uid: template.uid, rules: rules)
        setLook(nil, for: template.uid)
        load()
    }
    func save(_ role: RecapTemplate.Role, outline: String) throws {
        guard let store else { return }
        try store.save(role, outline: outline)
        load()
    }
}

struct TemplatesSettingsScreen: View {
    @StateObject private var model: RecapTemplatesModel
    let onDeviceOnly: Bool
    @State private var creating = false
    @StateObject private var ideas: TemplateIdeasModel
    @State private var opening: TemplateIdea?
    /// Delete from the hold menu or a swipe, confirmed first (like Shortcuts).
    @State private var deleting: RecapTemplate?
    /// FMT1: how every recap is laid out. `AccountText`, so it never closes a template's hold menu.
    @AccountText(RecapWritingStyle.key) private var style = RecapWritingStyle.standard.rawValue
    @MainActor init(model: RecapTemplatesModel? = nil, ideas: TemplateIdeasModel? = nil, onDeviceOnly: Bool) {
        _model = StateObject(wrappedValue: model ?? RecapTemplatesModel()); self.onDeviceOnly = onDeviceOnly
        _ideas = StateObject(wrappedValue: ideas ?? TemplateIdeasModel())
    }
    /// New Recaps Use and Recap Style, in their own section (its own property keeps the body quick to type-check).
    private var defaultsSection: some View {
        Section {
            // TPL4: the format the one recap is written in, never a second write-up.
            Picker("New Recaps Use", selection: Binding(
                get: { model.writeDefault.flatMap { $0.role == nil ? $0.uid : nil } ?? "" },
                set: { uid in try? model.setDefault(model.templates.first { $0.uid == uid && $0.role == nil }) })) {
                Text(model.templates.first { $0.role == .conversation }?.name ?? "Conversation recap").tag("")
                ForEach(model.templates.filter { $0.role == nil }) { Text($0.name).tag($0.uid) }
            }.accessibilityIdentifier("template.newRecapsUse")
            // FMT1: the scholarly style every recap is drawn in; switching rewrites nothing.
            Picker("Recap Style", selection: $style) {
                ForEach(RecapWritingStyle.allCases) { Text($0.title).tag($0.rawValue) }
            }.accessibilityIdentifier("template.recapStyle")
        } footer: {
            Text("New recaps use this format unless a routine picks another.")
        }
    }
    var body: some View {
        List { RecapRows {
            // The two pickers have their own first section, above the built-in templates.
            defaultsSection
            if !ideas.items.isEmpty {
                Section {
                    ForEach(ideas.items) { idea in
                        Button { opening = idea } label: {
                            RulePickRow(symbol: idea.symbol, tint: TemplateIdeaRow.tint(idea), title: idea.suggestedName, trailing: idea.cadence())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens a new template for these recordings")
                        .accessibilityIdentifier("templateIdea." + idea.key)
                        .swipeActions { Button("Dismiss", systemImage: "xmark") { ideas.dismiss(idea) }.tint(.gray) }
                        .contextMenu { Button("Not Interested", systemImage: "hand.thumbsdown") { ideas.dismiss(idea) } }
                    }
                } header: { Text("Ideas") } footer: {
                    Text("From conversations that keep coming up.")
                }
            }
            Section {
                ForEach(model.templates.filter { $0.role != nil }) { template in
                    NavigationLink { TemplateEditorScreen(template: template, model: model, drafter: ideas.drafter) } label: {
                        TemplateRow(template: template, look: model.look(template))
                    }.accessibilityIdentifier("template." + (template.role?.rawValue ?? template.uid))
                }
            } header: { Text("Built In") }
            if onDeviceOnly {
                Section {
                    Label("Nightly recaps require cloud processing", systemImage: "icloud.slash")
                        .foregroundStyle(.secondary)
                } footer: { Text("On-Device Only is on.") }
            }
            Section {
                ForEach(model.templates.filter { $0.role == nil }) { template in
                    NavigationLink { TemplateEditorScreen(template: template, model: model, drafter: ideas.drafter) } label: {
                        TemplateRow(template: template, look: model.look(template))
                    }
                    // Press and hold, like a shortcut in Shortcuts.
                    .contextMenu {
                        Button("Duplicate", systemImage: "plus.square.on.square") { _ = try? model.duplicate(template) }
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = template }
                    }
                    .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { deleting = template } }
                }.onMove(perform: model.move)
                Button { creating = true } label: { Label("New Template", systemImage: "plus") }
            } header: { Text("For Routines") } footer: {
                Text("A routine can choose one of these instead of the conversation default.")
            }
        } }.recapGroupedList().listStyle(.insetGrouped)
            .navigationTitle("Templates").navigationBarTitleDisplayMode(.inline)
            .toolbar { EditButton() }
            .onAppear { model.load(); model.sweepPictures(); ideas.refresh(rules: model.rules.rules, templates: model.templates) }
            .onChange(of: model.templates) { _, templates in ideas.refresh(rules: model.rules.rules, templates: templates) }
            .confirmationDialog("Delete \(deleting?.name ?? "template")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { template in
                Button("Delete Template", role: .destructive) { try? model.delete(template); deleting = nil }
            } message: { _ in Text("Routines using it will use the conversation default.") }
            .hostedSheet(item: $opening) { idea in
                NavigationStack { TemplateIdeaSheet(idea: idea, model: model, drafter: ideas.drafter) }
            }
            .hostedSheet(isPresented: $creating) {
                NavigationStack {
                    TemplateEditorScreen(template: RecapTemplate(uid: "", name: "", outline: "", role: nil), model: model, isNew: true, drafter: ideas.drafter)
                }
            }
    }
}

/// The named list is shared with Settings, including each outline. Empty uid is no override.
struct RuleRecapTemplatePicker: View {
    @Binding var selected: String
    @ObservedObject var model: RecapTemplatesModel
    var ruleTitle: String? = nil
    @Environment(\.dismiss) private var dismiss
    private var effectiveSelection: String {
        model.templates.contains { $0.role == nil && $0.uid == selected } ? selected : ""
    }
    var body: some View {
        List { RecapRows {
            if let ruleTitle {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ruleTitle).font(.headline)
                        Text("Afterwards › Recap template").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                choice("Use Conversation Default", uid: "", outline: model.templates.first { $0.role == .conversation }?.outline ?? RecapTemplates.conversationOutline)
            }
            Section {
                ForEach(model.templates.filter { $0.role == nil }) { template in
                    choice(template.name, uid: template.uid, outline: template.outline)
                }
            } header: { Text("Templates") } footer: {
                Text("Applies to conversations that start while this routine is active. The nightly recap keeps its own template.")
            }
        } }.recapGroupedList()
        .navigationTitle("Recap Template").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() } } }
        .onAppear { model.load() }
    }
    private func choice(_ title: String, uid: String, outline: String) -> some View {
        Button { selected = uid } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundStyle(.primary)
                    Text(outline).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                    .opacity(effectiveSelection == uid ? 1 : 0)
            }.padding(.vertical, 4)
        }.buttonStyle(.plain).accessibilityAddTraits(effectiveSelection == uid ? .isSelected : [])
    }
}

struct RuleRecapTemplateToken: View {
    @Binding var action: RuleAction
    @StateObject private var model = RecapTemplatesModel()
    var ruleTitle: String? = nil
    var body: some View {
        if case .recapTemplate(let uid) = action {
            NavigationLink {
                RuleRecapTemplatePicker(selected: Binding(get: {
                    if case .recapTemplate(let uid) = action { return uid }; return ""
                }, set: { action = .recapTemplate($0) }), model: model, ruleTitle: ruleTitle)
            } label: {
                Text(model.templates.first { $0.role == nil && $0.uid == uid }?.name ?? "Use Conversation Default")
                    .fontWeight(.semibold).foregroundStyle(Color.accentColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A template in the list: its icon, its name, and its sections in plain words (no notes or context).
struct TemplateRow: View {
    let template: RecapTemplate
    let look: IconLook
    var body: some View {
        HStack(spacing: 12) {
            LookIcon(look: look, store: .templates, side: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(template.name)
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.vertical, 3)
    }
    private var summary: String {
        if template.role != .day && RecapTemplates.isAuto(template.outline) { return RecapTemplates.autoDescription }
        let headings = template.headings
        return headings.isEmpty ? (RecapTemplates.context(template.outline) ?? "") : headings.joined(separator: " · ")
    }
}
