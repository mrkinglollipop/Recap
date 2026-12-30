import SwiftUI

/// TPLE: a template has a name, a plain sentence describing its purpose and one row per section.
/// Each section can have a note, stored as "Heading: note". Reorder with the handles, remove by swiping or
/// tapping minus, and add with Add Section. Start from an example or suggest sections from the name and purpose.
/// No sections means Auto: each recap picks its own. `RecapTemplates.compose` handles storage.
struct TemplateEditorScreen: View {
    struct Row: Identifiable, Equatable {
        let id = UUID(); var text: String; var note = ""
        /// A stored entry: "Heading" or "Heading: what goes here".
        init(entry: String) {
            text = RecapTemplates.heading(entry)
            if let colon = entry.firstIndex(of: ":") { note = entry[entry.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        }
        init(text: String, note: String = "") { self.text = text; self.note = note }
    }
    /// A section's optional "what goes here" line; the whole template still fits `maxOutlineScalars`.
    static let maxNoteScalars = 80

    let template: RecapTemplate
    @ObservedObject var model: RecapTemplatesModel
    let isNew: Bool
    /// TIDEA: a template from an idea can also add the rule that applies it going forward.
    let idea: TemplateIdea?
    let drafter: TemplateIdeaDrafter?
    @State private var name: String
    @State private var purpose: String
    @State private var rows: [Row]
    @State private var addRule = true
    @State private var deleting = false
    @State private var saved = false
    @State private var suggesting = false
    @State private var error: String?
    /// The template's icon, saved with it (`TemplateLooks`).
    @State private var look: IconLook
    @State private var picking = false
    /// Which field has the keyboard. Return moves on or ends, a drag on the form or Done above the keyboard puts it away.
    enum Field: Hashable { case name, purpose, section(Row.ID), note(Row.ID) }
    @FocusState private var focused: Field?
    @Environment(\.dismiss) private var dismiss

    /// `draft` starts the editor with an unsaved outline (ideas, tests); nil starts from the saved one.
    init(template: RecapTemplate, model: RecapTemplatesModel, draft: String? = nil, isNew: Bool = false, nameDraft: String? = nil,
         idea: TemplateIdea? = nil, drafter: TemplateIdeaDrafter? = nil) {
        self.template = template; self.model = model; self.isNew = isNew; self.idea = idea; self.drafter = drafter
        let stored = draft ?? template.outline
        _name = State(initialValue: nameDraft ?? template.name)
        _purpose = State(initialValue: RecapTemplates.context(stored) ?? "")
        // The built-in conversation outline is Auto: shown as no sections, which is what it does.
        let auto = template.role == .conversation && RecapTemplates.isAuto(stored)
        _rows = State(initialValue: auto ? [] : RecapTemplates.entries(RecapTemplates.withoutContext(stored)).map { Row(entry: $0) })
        var look = model.look(template)
        if isNew, let idea { look.symbol = idea.symbol; look.color = TemplateIdeaRow.color(idea).rawValue; look.image = nil }
        _look = State(initialValue: look)
    }

    private var isNightly: Bool { template.role == .day }
    /// A colon or `·` in a name would split the entry, so they become a dash and a comma.
    private var sections: [String] {
        rows.map { TemplateIdeas.clean($0.text.replacingOccurrences(of: ":", with: " –").replacingOccurrences(of: "·", with: ",")) }.filter { !$0.isEmpty }
    }
    private var entries: [String] {
        rows.compactMap { row in
            let heading = TemplateIdeas.clean(row.text.replacingOccurrences(of: ":", with: " –").replacingOccurrences(of: "·", with: ","))
            guard !heading.isEmpty else { return nil }
            let note = TemplateIdeas.clean(row.note.replacingOccurrences(of: "·", with: ","))
            return note.isEmpty ? heading : heading + ": " + note
        }
    }
    /// What is saved. No sections and no sentence on the conversation default is the built-in Auto outline.
    private var composed: String {
        let headings = entries.joined(separator: " · ")
        if headings.isEmpty && purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && template.role == .conversation {
            return RecapTemplates.conversationOutline
        }
        return RecapTemplates.compose(headings: headings, context: isNightly ? "" : purpose)
    }
    private var canSuggest: Bool {
        drafter != nil && !isNightly && !ProviderSettings.shared.onDeviceOnly
            && !(name + purpose).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in Form { RecapRows {
            // At the top, so a Save that is refused always shows why, however long the template is.
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityIdentifier("template.error") }
                    .id("template.error")
            }
            Section {
                VStack(spacing: 10) {
                    Button { picking = true } label: { LookIcon(look: iconLook, store: .templates, side: 64) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Icon").accessibilityIdentifier("template.icon")
                    if template.role == nil {
                        TextField("Name", text: $name, prompt: Text("Sermon notes"))
                            .font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                            .focused($focused, equals: .name)
                            .submitLabel(.done).onSubmit { focused = nil }
                            .accessibilityLabel("Template name").accessibilityIdentifier("template.name")
                    } else { Text(template.name).font(.title3.weight(.semibold)) }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 6)
                if !isNightly {
                    TextField("What it’s for", text: $purpose, prompt: Text("What these recordings are, and what to focus on"), axis: .vertical)
                        .lineLimit(2...5)
                        .focused($focused, equals: .purpose)
                        .accessibilityLabel("Template context").accessibilityIdentifier("template.context")
                }
            } footer: {
                if template.role == .conversation { Text("Used for new recaps unless New Recaps Use or a routine picks another template.") }
                else if isNightly { Text("Used for each day’s nightly recap.") }
            }

            Section {
                ForEach($rows) { $row in
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Section", text: $row.text)
                            .focused($focused, equals: .section(row.id))
                            .submitLabel(.next)
                            .onSubmit { submit(row) }
                            .accessibilityLabel("Section").accessibilityIdentifier("template.section")
                        // Optional: what belongs under this section. The recap writers read it as emphasis only.
                        if !row.text.trimmingCharacters(in: .whitespaces).isEmpty || !row.note.isEmpty {
                            TextField("What goes here", text: $row.note, prompt: Text("What goes here (optional)"))
                                .focused($focused, equals: .note(row.id))
                                .submitLabel(.done).onSubmit { focused = nil }
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityLabel("What goes here").accessibilityIdentifier("template.sectionNote")
                        }
                    }
                }
                .onDelete { rows.remove(atOffsets: $0) }
                .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
                Button { add() } label: { Label("Add Section", systemImage: "plus.circle.fill") }
                    .disabled(rows.count >= RecapTemplates.maxHeadings)
                    .accessibilityIdentifier("template.addSection")
                if canSuggest {
                    Button { suggest() } label: {
                        HStack {
                            Label(rows.isEmpty ? "Suggest Sections" : "Suggest Again", systemImage: "wand.and.stars")
                            if suggesting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(suggesting)
                    .accessibilityIdentifier("template.suggest")
                }
            } header: { Text("Sections") } footer: {
                if rows.isEmpty && !isNightly { Text("None: each recap picks sections that fit it.") }
            }

            if isNew && rows.isEmpty && name.isEmpty && purpose.isEmpty {
                Section("Start From") {
                    ForEach(TemplateStarter.all) { starter in
                        Button { apply(starter) } label: {
                            RulePickRow(symbol: starter.symbol, tint: starter.color.color, title: starter.name)
                        }.buttonStyle(.plain)
                    }
                }
            }

            if let idea, idea.rule(templateUID: "") != nil {
                Section {
                    Toggle("Use for \(idea.title)", isOn: $addRule).accessibilityIdentifier("template.ideaRule")
                } footer: { Text("Future recordings use this template. Existing recaps keep their format.") }
            }

            if let builtIn = template.builtInOutline, !isNew {
                Section {
                    Button("Reset to Built-in Default") { reset(to: builtIn) }
                        .disabled(composed == builtIn)
                }
            }
            if !isNew {
                Section {
                    if template.role == nil {
                        Button("Duplicate") {
                            do { _ = try model.duplicate(template); dismiss() } catch { self.error = "The template could not be duplicated." }
                        }
                    }
                    if template.role == nil { Button("Delete Template", role: .destructive) { deleting = true } }
                } footer: { Text("Changes apply to future recaps. Existing recaps keep their format.") }
            }
        } }.recapGroupedList()
        .onChange(of: error) { _, error in
            if error != nil { withAnimation { proxy.scrollTo("template.error", anchor: .top) } }
        } }
        .environment(\.editMode, .constant(rows.isEmpty ? .inactive : .active))
        .navigationTitle(isNew ? "New Template" : "Edit Template").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .onChange(of: rows) { _, _ in error = nil }
        .onChange(of: purpose) { _, _ in error = nil }
        .onChange(of: name) { _, _ in error = nil }
        .confirmationDialog("Delete \(template.name)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Template", role: .destructive) {
                do { try model.delete(template); dismiss() } catch { self.error = "The template could not be deleted." }
            }
        } message: { Text("Routines using it will use the conversation default.") }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { focused = nil } }
        }
        .sheet(isPresented: $picking) { IconPickerSheet(look: lookBinding, store: .templates) }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save", systemImage: "checkmark", role: .confirm) { save() }.accessibilityIdentifier("template.save") }
        }
    }

    /// The icon with the name as typed, which seeds Image Playground.
    private var iconLook: IconLook { var shown = look; shown.name = name; return shown }
    private var lookBinding: Binding<IconLook> {
        Binding(get: { iconLook }, set: { look = $0 })
    }
    /// Like a list in Reminders: Return on a named section starts the next one; Return on an empty last one removes it and
    /// puts the keyboard away.
    private func submit(_ row: Row) {
        guard row.id == rows.last?.id else { focused = nil; return }
        if row.text.trimmingCharacters(in: .whitespaces).isEmpty {
            withAnimation { rows.removeAll { $0.id == row.id } }
            focused = nil
        } else if rows.count < RecapTemplates.maxHeadings {
            add()
        } else {
            focused = nil
        }
    }
    private func add() {
        guard rows.count < RecapTemplates.maxHeadings else { return }
        let row = Row(text: "")
        withAnimation { rows.append(row) }
        focused = .section(row.id)
    }
    private func apply(_ starter: TemplateStarter) {
        withAnimation {
            name = starter.name; purpose = starter.purpose
            look.symbol = starter.symbol; look.color = starter.color.rawValue; look.image = nil
            rows = starter.sections.map { Row(entry: $0) }
        }
    }
    private func reset(to builtIn: String) {
        withAnimation {
            purpose = ""
            rows = template.role == .conversation ? [] : RecapTemplates.entries(builtIn).map { Row(entry: $0) }
        }
        error = nil
    }
    private func suggest() {
        guard let drafter else { return }
        suggesting = true
        Task {
            let draft = await drafter.suggest(name: name, purpose: purpose)
            suggesting = false
            guard let draft else { error = "Sections couldn’t be suggested. Add them yourself or try again."; return }
            withAnimation {
                rows = draft.headings.map { Row(text: $0) }
                if purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { purpose = draft.context }
                if template.role == nil && name.trimmingCharacters(in: .whitespaces).isEmpty { name = draft.name }
            }
        }
    }
    private func save() {
        guard !saved else { return }
        if let long = sections.map(RecapTemplates.heading).first(where: { $0.unicodeScalars.count > RecapTemplates.maxHeadingScalars }) {
            error = "Shorten “\(long.prefix(20))…” to \(RecapTemplates.maxHeadingScalars) characters."; return
        }
        if rows.contains(where: { TemplateIdeas.clean($0.note).unicodeScalars.count > Self.maxNoteScalars }) {
            error = "Keep each “What goes here” to \(Self.maxNoteScalars) characters."; return
        }
        do {
            let created = try model.save(template: template, name: name, outline: composed, isNew: isNew)
            if let idea, addRule, let rule = idea.rule(templateUID: created.uid) { model.rules.save(rule) }
            if isNew || look != model.look(template) { model.setLook(look, for: created.uid) }
            saved = true
            dismiss()
        } catch let invalid as RecapTemplates.Invalid {
            error = Self.message(invalid, nightly: isNightly)
        } catch {
            self.error = "The template could not be saved."
        }
    }
    /// The store's limits, said without its syntax.
    static func message(_ invalid: RecapTemplates.Invalid, nightly: Bool) -> String {
        switch invalid {
        case .empty: return nightly ? "Add at least one section." : "Add a section, or say what it’s for."
        case .tooLong, .tooManyBytes: return "That’s a bit long. Shorten the sections or what it’s for."
        case .tooManyHeadings: return "Use at most \(RecapTemplates.maxHeadings) sections."
        case .headingTooLong: return "Keep each section to \(RecapTemplates.maxHeadingScalars) characters."
        case .nameEmpty: return "Add a name."
        case .nameTooLong: return "Keep the name to \(RecapTemplates.maxNameScalars) characters."
        }
    }
}

/// Examples a new template can start from: general kinds of recording, each fully editable after.
struct TemplateStarter: Identifiable {
    let name: String
    let symbol: String
    let color: RoutineColor
    let purpose: String
    let sections: [String]
    var id: String { name }
    static let all: [TemplateStarter] = [
        .init(name: "Meeting", symbol: "person.3.fill", color: .blue, purpose: "A meeting. Focus on what was decided and who does what.",
              sections: ["Decisions", "Action items: who does what, by when", "Open questions"]),
        .init(name: "Class or Sermon", symbol: "book.fill", color: .orange, purpose: "A talk or lesson. Focus on the main points and what to take away.",
              sections: ["Main points", "Key quotes", "Takeaways: what to do with it"]),
        .init(name: "Appointment", symbol: "stethoscope", color: .red, purpose: "An appointment with a doctor or advisor. Focus on advice and next steps.",
              sections: ["Reason for visit", "What we learned", "Next steps: tests, medicines, follow-up visits"]),
        .init(name: "Call", symbol: "phone.fill", color: .green, purpose: "A phone or video call.",
              sections: ["Purpose", "Key points", "Follow-ups"]),
        .init(name: "Interview", symbol: "person.crop.rectangle.fill", color: .indigo, purpose: "An interview. Focus on the candidate’s answers.",
              sections: ["Background", "Strengths", "Concerns", "Next steps"]),
        .init(name: "Brainstorm", symbol: "lightbulb.fill", color: .yellow, purpose: "Thinking out loud. Keep every idea, briefly.",
              sections: ["Ideas", "Favorites", "Next steps"])]
}
