import SwiftUI
import MapKit
import CoreLocation
import GRDB

/// SCH: kept separate from provider settings so other Settings rows merge independently.
struct RecordingRulesSettingsSection: View {
    @ObservedObject var store: RecordingRuleStore = .shared
    var body: some View {
        Section {
            SettingsPageLink(.recordingRules) { RecordingRulesView(store: store) } label: {
                LabeledContent {
                    Text(onCount == 0 ? "Off" : "\(onCount) on")
                } label: { Label("Routines", systemImage: "square.2.layers.3d") }
            }.accessibilityIdentifier("recordingRules.settings")
        }
    }
    private var onCount: Int { store.routines.filter(\.enabled).count }
}

/// Routines uses a Shortcuts-style library: an Ideas gallery, then coloured cards with individual switches.
/// Tap to edit, hold to duplicate or delete, or tap + to add a routine.
/// The old type name keeps Settings, Places and Siri links intact.
struct RecordingRulesView: View {
    @ObservedObject var store: RecordingRuleStore
    var calendarSource: RuleCalendarSource? = CaptureRuntime.shared.rules?.calendarSource
    @ObservedObject var locationAuthorization: PlaceRuleAuthorization = .shared
    /// Only for a screen with no `routineEditingHost` above it; Settings has one, so a fold or unfold keeps the editor.
    @State private var localEditing: RoutineDraft?
    @Environment(\.routineEditingHost) private var editingHost
    /// Delete from the hold menu asks once, like Shortcuts.
    @State private var deleting: Routine?
    @StateObject private var templates = RecapTemplatesModel()
    @ObservedObject private var firingLog = RuleFiringLog.shared
    @ScaledMetric private var cardWidth: CGFloat = 150
    /// Ideas the owner marked Not Interested stay gone, like template ideas.
    @AccountText(RoutineIdea.dismissedKey) private var dismissedRaw = ""
    private var dismissedIdeas: Set<String> { Set(dismissedRaw.split(separator: ",").map(String.init)) }
    private func dismissIdea(_ idea: RoutineIdea) {
        withAnimation { dismissedRaw = (dismissedIdeas.union([idea.id])).sorted().joined(separator: ",") }
    }
    var body: some View {
        let routines = store.routines
        // A scroll view, not a List, like the Shortcuts library: a List row lifts as a whole when a card in it is
        // held, so the grid flashed before the held card's menu came up.
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                let ideas = RoutineIdea.all.filter { !dismissedIdeas.contains($0.id) }
                if routines.count < 5, !ideas.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        RoutinesHeader("Ideas")
                        // B3: pad the whole group so the scroll view stays off the horizontal safe-area edges and the cards
                        // do not run under the folded Duo's right rail.
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 10) {
                                ForEach(ideas) { idea in
                                    RoutineIdeaCard(idea: idea) { edit(RoutineDraft(routine: idea.routine(), isNew: true)) }
                                        .contextMenu {
                                            Button("Not Interested", systemImage: "hand.thumbsdown") { dismissIdea(idea) }
                                        }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                if store.rules.contains(where: { $0.enabled && !$0.watchedPlaces.isEmpty }), let message = locationAuthorization.state.message {
                    VStack(alignment: .leading, spacing: 4) { PlaceRuleAuthorizationNotice(message: message) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color.recapGroupedCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .padding(.horizontal, 16)
                }
                if store.rules.contains(where: { $0.enabled && $0.usesCalendar }), let calendarSource, !calendarSource.authorized {
                    VStack(alignment: .leading, spacing: 4) {
                        PlaceRuleAuthorizationNotice(message: "Calendar access is off, so routines that use your calendar don’t run.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color.recapGroupedCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.horizontal, 16)
                }
                if routines.isEmpty {
                    ContentUnavailableView("No Routines", systemImage: "square.stack.3d.up.fill", description: Text("Tap an idea or + to make one."))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        RoutinesHeader("My Routines")
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: cardWidth), spacing: 10)], spacing: 10) {
                            ForEach(routines) { routine in
                                RoutineCard(routine: routine, line: line(for: routine), enabled: Binding(get: { routine.enabled }, set: { on in
                                    store.setRoutineEnabled(routine.id, on)
                                    if on && routine.steps.contains(where: { !$0.watchedPlaces.isEmpty }) { locationAuthorization.requestForSavedPlace() }
                                })) {
                                    edit(RoutineDraft(routine: routine, isNew: false))
                                }
                                .contextMenu {
                                    Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(routine) }
                                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = routine }
                                }
                            }
                        }
                        Text("Don’t record wins when routines disagree. Pause and Resume hold until the next change.")
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
                    }
                    .padding(.horizontal, 16)
                }
                RoutinesHistoryLink().padding(.horizontal, 16)
            }
            .padding(.vertical, 12)
        }
        .background(Color.recapGroupedBackground)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Routines").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            templates.load()
            PictureStore.routines.sweep(keeping: Set(store.rules.compactMap { $0.routine?.image }))
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Routine", systemImage: "plus") { edit(.blank()) }
                    .accessibilityIdentifier("recordingRules.add")
            }
        }
        .confirmationDialog(deleting.map { "Delete “\($0.name)”?" } ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { routine in
            Button("Delete Routine", role: .destructive) { store.deleteRoutine(routine.id) }
        }
        .sheet(item: $localEditing) { draft in RoutineEditSheet(request: request(for: draft)) }
    }

    private func request(for draft: RoutineDraft) -> RoutineEditRequest {
        RoutineEditRequest(draft: draft, store: store, calendarSource: calendarSource, locationAuthorization: locationAuthorization)
    }
    private func edit(_ draft: RoutineDraft) {
        if let editingHost { editingHost.present(request(for: draft)) } else { localEditing = draft }
    }

    /// One quiet line: Off, how many steps, then when it last ran.
    private func line(for routine: Routine) -> String {
        let shared = store.routines.filter { $0.name == routine.name }.count > 1
        let detail = shared && routine.steps.count == 1 ? routine.steps[0].triggerPhrase() : nil
        if let missing = routine.steps.lazy.compactMap(\.missingChoice).first { return "Its \(missing) was deleted. Tap to fix." }
        guard routine.enabled else { return ["Off", detail].compactMap { $0 }.joined(separator: " · ") }
        let ran = routine.steps.compactMap { firingLog.lastRun(of: $0.id) }.max { $0.time < $1.time }
        let steps: String
        if routine.steps.count == 1 {
            steps = routine.steps[0].actions.map { (action: RuleAction) -> String in
                guard case .recapTemplate(let uid) = action else { return action.summary }
                return "Template: " + (templates.templates.first { $0.role == nil && $0.uid == uid }?.name ?? "Default")
            }.joined(separator: ", ")
        } else {
            steps = "\(routine.steps.count) steps"
        }
        return [steps, detail, ran.map(RuleRunText.text)].compactMap { $0 }.joined(separator: " · ")
    }
    private func duplicate(_ routine: Routine) {
        var copy = routine
        copy.info.id = UUID(); copy.info.name = routine.name + " Copy"
        copy.steps = routine.steps.map { var step = $0; step.id = UUID(); return step }
        store.save(copy)
    }
}

/// A section title on the Routines library, in the grouped list header's style.
struct RoutinesHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.title3.weight(.semibold)).foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
    }
}

/// "Ran today 8:00 PM", "Last ran Tuesday" or a date a week on: the quiet line under a routine.
enum RuleRunText {
    static func text(_ lastFiring: RuleFiring) -> String {
        let date = RuleFiringDay.date(lastFiring.time)
        if Calendar.current.isDateInToday(date) { return "Ran today " + RuleFiringDay.clock(lastFiring.time) }
        let formatter = DateFormatter()
        formatter.dateFormat = Date().timeIntervalSince(date) >= 7 * 24 * 60 * 60 ? "MMM d, yyyy" : "EEEE"
        return "Last ran " + formatter.string(from: date)
    }
}

/// The rule a sheet edits. A nil rule starts at New Rule's trigger list; a new rule starts at its trigger screen;
/// a saved rule opens on the rule screen.
struct RuleDraft: Identifiable {
    enum Kind { case time, place, calendar }
    let id = UUID()
    var rule: RecordingRule?
    var isNew: Bool
    init(rule: RecordingRule, isNew: Bool) { self.rule = rule; self.isNew = isNew }
    /// New Rule: pick a trigger first.
    init() { rule = nil; isNew = true }
    init(kind: Kind) {
        let trigger: RuleTriggerKind = switch kind { case .time: .time; case .place: .place; case .calendar: .calendar }
        rule = trigger.newRule; isNew = true
    }
}

/// The rule sheet: New Rule (screen 2) → trigger (3) → rule (4), with Add Action (5) over the rule. Editing a saved
/// rule opens on screen 4; its When row goes to screen 3. Nothing is kept until Save.
struct RecordingRuleEditor: View {
    enum Step: Hashable { case trigger, rule, condition(Int) }
    private enum Root { case chooser, trigger, rule }
    private let root: Root
    @State private var rule: RecordingRule
    @State private var path: [Step] = []
    @StateObject private var placeSelection: PlaceRuleSelection
    let calendarSource: RuleCalendarSource?
    let onSave: (RecordingRule) -> Void
    /// A saved step offers Delete Step; nothing is gone until the routine is saved.
    let onDelete: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(draft: RuleDraft, calendarSource: RuleCalendarSource?, onSave: @escaping (RecordingRule) -> Void, placeSelection: PlaceRuleSelection? = nil,
         onDelete: (() -> Void)? = nil) {
        root = draft.rule == nil ? .chooser : draft.isNew ? .trigger : .rule
        let rule = draft.rule ?? RuleTriggerKind.time.newRule!
        _rule = State(initialValue: rule)
        _placeSelection = StateObject(wrappedValue: placeSelection ?? PlaceRuleSelection(place: rule.place ?? Self.blankPlace))
        self.calendarSource = calendarSource; self.onSave = onSave; self.onDelete = draft.isNew ? nil : onDelete
    }
    static let blankPlace = PlaceRule(name: "", latitude: .nan, longitude: .nan, radius: 200)

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch root {
                case .chooser: RuleTriggerChooser(pick: pick, cancel: { dismiss() })
                case .trigger: triggerScreen
                case .rule: ruleScreen
                }
            }
            .navigationDestination(for: Step.self) { step in
                switch step {
                case .trigger: triggerScreen
                case .rule: ruleScreen
                case .condition(let index): RuleConditionEditor(condition: condition(index), calendarSource: calendarSource)
                }
            }
        }
        .onChange(of: placeSelection.place) { _, place in
            // NaN coordinates never compare equal, so only a picked place is copied back.
            guard placeSelection.canSave, case .place(let current) = rule.trigger.thing, current != place else { return }
            rule.trigger.thing = .place(place)
        }
    }

    /// New rules show Cancel and Next; a saved rule's trigger is a page under its rule, with Back.
    private var editingSaved: Bool { root == .rule }
    private var triggerScreen: some View {
        RuleTriggerScreen(rule: $rule, placeSelection: placeSelection, calendarSource: calendarSource, isNew: !editingSaved,
                          valid: triggerValid, cancel: { dismiss() }, next: { path.append(.rule) })
    }
    private var ruleScreen: some View {
        RuleScreen(rule: $rule, canSave: triggerValid && rule.isComplete, pushed: root != .rule, showTrigger: showTrigger,
                   addCondition: addCondition, cancel: { dismiss() }, save: save,
                   delete: onDelete.map { delete in { delete(); dismiss() } })
    }
    /// From the rule screen, a new condition opens on its own page, where its value is set.
    private func addCondition(_ kind: RuleConditionKind) {
        rule.conditions.append(kind.make())
        path.append(.condition(rule.conditions.count - 1))
    }
    private func pick(_ kind: RuleTriggerKind) {
        guard let fresh = kind.newRule else { return }
        rule = fresh
        placeSelection.place = fresh.place ?? Self.blankPlace
        path = [.trigger]
    }
    /// Back to the trigger screen this rule came from, or a page for a saved rule's trigger.
    private func showTrigger() {
        if !editingSaved, path.last == .rule { path.removeLast() } else { path.append(.trigger) }
    }
    private var triggerValid: Bool {
        switch rule.trigger.thing {
        case .time(let window): if window.weekdays.isEmpty { return false }
        case .place: if !placeSelection.canSave { return false }
        case .focus(let focus): if focus.id.isEmpty { return false }
        default: break
        }
        return rule.conditions.allSatisfy(\.isComplete)
    }
    private func condition(_ index: Int) -> Binding<RuleCondition> {
        Binding(get: { rule.conditions.indices.contains(index) ? rule.conditions[index] : .days([]) },
                set: { if rule.conditions.indices.contains(index) { rule.conditions[index] = $0 } })
    }
    private static func named(_ place: PlaceRule) -> PlaceRule {
        var place = place
        place.name = place.name.trimmingCharacters(in: .whitespaces)
        if place.name.isEmpty { place.name = "Place" }
        return place
    }
    private func save() {
        var saved = rule
        if case .place = saved.trigger.thing { saved.trigger.thing = .place(Self.named(placeSelection.place)) }
        if case .focus(let focus) = saved.trigger.thing { saved.trigger.thing = .focus(.named(focus.name.trimmingCharacters(in: .whitespaces))) }
        saved.conditions = saved.conditions.map { condition in
            if case .place(let id, let place, let inside) = condition { return .place(id: id, Self.named(place), inside: inside) }
            if case .focus(let focus, let on) = condition { return .focus(.named(focus.name.trimmingCharacters(in: .whitespaces)), on: on) }
            return condition
        }
        onSave(saved); dismiss()
    }
}

/// Screen 2: pick a trigger, like Shortcuts' New Automation list. Only the triggers that work are listed.
struct RuleTriggerChooser: View {
    let pick: (RuleTriggerKind) -> Void
    let cancel: () -> Void
    @State private var query = ""
    var body: some View {
        List { RecapRows {
            ForEach(RuleTriggerKind.Group.allCases, id: \.self) { group in
                let kinds = RuleTriggerKind.chooserKinds.filter { $0.group == group && matches($0.title) }
                if !kinds.isEmpty {
                    Section(group.rawValue) {
                        ForEach(kinds) { kind in
                            Button { pick(kind) } label: {
                                RulePickRow(symbol: kind.symbol, tint: kind.tint, title: kind.title,
                                            trailing: nil, enabled: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
        .accessibilityIdentifier("recordingRules.triggerList")
        .searchable(text: $query, prompt: "Search")
        .navigationTitle("New Step").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel, action: cancel) } }
    }
    private func matches(_ title: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || title.localizedCaseInsensitiveContains(query)
    }
}

/// Screen 3: the trigger's own value (today's time, place and calendar editors), its moments as a checked list,
/// Only if conditions.
struct RuleTriggerScreen: View {
    @Binding var rule: RecordingRule
    @ObservedObject var placeSelection: PlaceRuleSelection
    let calendarSource: RuleCalendarSource?
    let isNew: Bool
    let valid: Bool
    let cancel: () -> Void
    let next: () -> Void
    var body: some View {
        let kind = rule.triggerKind
        Form { RecapRows {
            switch rule.trigger.thing {
            case .time(let window):
                TimeRuleFields(window: Binding(get: { window }, set: { rule.trigger.thing = .time($0) }))
            case .place:
                PlaceRuleFields(selection: placeSelection)
            case .calendar(let match):
                CalendarRuleFields(rule: Binding(get: { match }, set: { rule.trigger.thing = .calendar($0) }), source: calendarSource)
            case .pendantBattery(let below):
                Section {
                    Picker("Below", selection: Binding(get: { below }, set: { rule.trigger.thing = .pendantBattery(below: $0) })) {
                        ForEach([10, 15, 20, 25, 30, 40, 50], id: \.self) { Text("\($0)%").tag($0) }
                    }
                } footer: {
                    Text("Rises Above waits for a few points of headroom.")
                }
            case .recapWritten(let match):
                ConversationMatchFields(match: Binding(get: { match }, set: { rule.trigger.thing = .recapWritten($0) }))
            case .focus(let focus):
                FocusRuleFields(focus: Binding(get: { focus }, set: { rule.trigger.thing = .focus($0) }))
            case .pendantConnected:
                Section {} footer: {
                    Text("Counts after two minutes away.")
                }
            default:
                EmptyView()
            }
            Section {
                ForEach(kind.moments, id: \.moment) { item in
                    let on = rule.trigger.moment == item.moment
                    Button {
                        rule.trigger.moment = item.moment
                        if item.moment == .while { rule.delivery = .quietly }
                    } label: {
                        HStack {
                            Text(item.title).foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            if on { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint).accessibilityHidden(true) }
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Section("Only If") {
                ForEach(Array(rule.conditions.enumerated()), id: \.offset) { index, condition in
                    let row = condition.row(locale: .current)
                    NavigationLink(value: RecordingRuleEditor.Step.condition(index)) {
                        LabeledContent(row.title) { Text(row.value) }
                    }
                }
                .onDelete { rule.conditions.remove(atOffsets: $0) }
                RuleAddConditionMenu(thing: rule.trigger.thing) { rule.conditions.append($0.make()) }
            }
        } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
        .navigationTitle(kind.title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isNew {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel, action: cancel) }
                // Icon and role, as today's editor: at regular width a text-only trailing bar button is left out of the
                // accessibility tree (measured in the RUL-B render tests), so VoiceOver could not reach it.
                ToolbarItem(placement: .confirmationAction) { Button("Next", systemImage: "arrow.right", role: .confirm, action: next).disabled(!valid) }
            }
        }
    }
}

/// Only If's Add Condition, on the trigger and rule screens: the conditions that fit the trigger, as a menu.
struct RuleAddConditionMenu: View {
    let thing: RuleThing
    let add: (RuleConditionKind) -> Void
    var body: some View {
        Menu {
            ForEach(RuleConditionKind.menuKinds(for: thing)) { kind in
                Button(kind.title) { add(kind) }
            }
        } label: {
            // The whole row opens the menu, not only the words.
            Label("Add Condition", systemImage: "plus")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
    }
}

/// Screen 4: the rule, like a Shortcuts automation. When (the trigger, tap to change it), then Do: one block per
/// action with its value as a tappable token. Drag reorders, swipe deletes.
struct RuleScreen: View {
    @Binding var rule: RecordingRule
    let canSave: Bool
    /// After a new rule's trigger: Back returns to it. A saved rule opens here, with Cancel.
    let pushed: Bool
    let showTrigger: () -> Void
    /// Adds the condition to the draft and opens its page.
    let addCondition: (RuleConditionKind) -> Void
    let cancel: () -> Void
    let save: () -> Void
    var delete: (() -> Void)? = nil
    @State private var addingAction = false
    /// What Send Commitments to Reminders has done so far (`RoutineReminders.Status`), for the Do footer.
    @State private var remindersLine = ""
    /// What Send to Agent has done so far (`RoutineAgentSend.Status`).
    @State private var agentLine = ""
    var body: some View {
        let kind = rule.triggerKind
        let detail = rule.triggerDetail()
        List { RecapRows {
            Text(rule.headline()).font(.headline).listRowBackground(Color.clear)
            Section("When") {
                Button(action: showTrigger) {
                    HStack(spacing: 12) {
                        RuleTile(symbol: kind.symbol, tint: kind.tint, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.triggerPhrase()).foregroundStyle(.primary)
                            if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityHint("Changes the trigger")
            }
            Section("Only If") {
                if rule.conditions.isEmpty { Text("Always").foregroundStyle(.secondary) }
                ForEach(Array(rule.conditions.enumerated()), id: \.offset) { index, condition in
                    let row = condition.row(locale: .current)
                    NavigationLink(value: RecordingRuleEditor.Step.condition(index)) {
                        LabeledContent(row.title) { Text(row.value) }
                    }
                }
                RuleAddConditionMenu(thing: rule.trigger.thing, add: addCondition)
            }
            Section {
                ForEach(Array(rule.actions.enumerated()), id: \.offset) { index, _ in
                    RuleActionBlock(action: Binding(get: { rule.actions.indices.contains(index) ? rule.actions[index] : .bookmark },
                                                    set: { if rule.actions.indices.contains(index) { rule.actions[index] = $0 } }), ruleTitle: rule.headline())
                }
                .onMove { rule.actions.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { rule.actions.remove(atOffsets: $0) }
            } header: { Text("Do") } footer: {
                // The moment changed under actions that need the other shape; Save waits until they go.
                if let missing = rule.missingChoice {
                    Text(missing == "agent" ? "The agent this step sends to was removed. Choose another, or remove the action."
                                            : "The \(missing) this step files into was deleted. Choose another, or remove the action.")
                } else if !rule.misfitActions.isEmpty, case .recapWritten = rule.trigger.thing {
                    Text("A Recap Is Written files conversations: only Add to Folder, Tag, Add to Topic, Mark Importance, Notify Me, Send Commitments to Reminders and Send to Agent run on it. Remove the others.")
                } else if case .recapWritten = rule.trigger.thing {
                    Text(doFooter)
                } else if !rule.misfitActions.isEmpty {
                    Text(rule.trigger.moment == .while ? "Start, Stop, Pause For and Bookmark need a “when” rule. Remove them or change the trigger."
                                                       : "Only Record Then and Don’t Record need a “while” rule. Remove them or change the trigger.")
                }
            }
            Section {
                Button("Add Action", systemImage: "plus") { addingAction = true }.frame(minHeight: 44)
            }
            if rule.isFilingStep { RoutinePastFilingSection(rule: rule) }
            // Only the choices that do something when this rule runs; a While rule has none yet, so no section.
            let deliveries = rule.isFilingStep ? [] : RuleDelivery.offered(for: rule.trigger.moment)
            if !deliveries.isEmpty {
                Section("Let Me Know") {
                    Picker("Let Me Know", selection: delivery) {
                        ForEach(deliveries, id: \.self) { delivery in Text(delivery.title).tag(delivery) }
                    }
                    .labelsHidden()
                    .onChange(of: rule.delivery) { _, delivery in
                        if delivery.postsNotification { Task { await LocalRuleNotifier.requestIfNeeded() } }
                    }
                }
            }
            if let delete {
                Section { Button("Delete Step", role: .destructive, action: delete).frame(minHeight: 44) }
            }
        } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
        .listRowSpacing(10).listSectionSpacing(10)
        .navigationTitle("Step").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !pushed { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel, action: cancel) } }
            ToolbarItem(placement: .confirmationAction) { Button("Save", systemImage: "checkmark", role: .confirm, action: save).disabled(!canSave) }
        }
        .sheet(isPresented: $addingAction) {
            RuleAddActionSheet(moment: rule.trigger.moment, filing: rule.isFilingStep, existing: rule.actions, pick: add)
        }
        .task(id: RoutineReminders.scope(of: rule)?.rawValue) { await refreshRemindersLine() }
        .task(id: RoutineAgentSend.send(of: rule)?.connection) { await refreshAgentLine() }
    }
    /// A Recap Is Written's Do footer: what the step does, and what its sends have done so far.
    private var doFooter: String {
        var parts = ["Runs once per matching recap. Your own choices win."]
        if RoutineReminders.scope(of: rule) != nil {
            parts.append("Sends each commitment once. " + remindersLine)
        }
        if let send = RoutineAgentSend.send(of: rule) {
            let to = RoutineAgentChoices.connection(send.connection).map { "\($0.name) (\($0.host))" } ?? "the agent you choose"
            parts.append("Send to Agent sends each new recap once to \(to): \(send.content.phrase), and your instructions. "
                         + "Never the transcript, audio or private conversations. " + agentLine)
        }
        return parts.joined(separator: " ")
    }
    private func refreshAgentLine() async {
        guard RoutineAgentSend.send(of: rule) != nil, let database = try? RecapStorage.shared.get().database else { return }
        let id = rule.id
        let status = try? await Task.detached(priority: .utility) { try database.queue.read { try RoutineAgentSend.status($0, rule: id) } }.value
        agentLine = (status ?? RoutineAgentSend.Status()).line
    }
    private func refreshRemindersLine() async {
        guard RoutineReminders.scope(of: rule) != nil, let database = try? RecapStorage.shared.get().database else { return }
        let id = rule.id
        let status = try? await Task.detached(priority: .utility) { try database.queue.read { try RoutineReminders.status($0, rule: id) } }.value
        remindersLine = (status ?? RoutineReminders.Status()).line
    }
    private var delivery: Binding<RuleDelivery> {
        Binding(get: { rule.delivery }, set: { choice in
            guard RuleDelivery.offered(for: rule.trigger.moment).contains(choice) else { return }
            rule.delivery = choice
        })
    }
    /// Only record then and Don't record replace each other: a rule holds one recording stretch. Likewise Start, Stop
    /// and Pause For: a When rule does one thing to recording (Bookmark goes with any of them).
    private func add(_ kind: RuleActionKind) {
        let action = kind.make()
        if action.isStretchOnly { rule.actions.removeAll(where: \.isStretchOnly) }
        if action.isRecordingMoment { rule.actions.removeAll(where: \.isRecordingMoment) }
        rule.actions.append(action)
        if case .notify = action { Task { await LocalRuleNotifier.requestIfNeeded() } }
        // The only place Reminders access is asked for: the routine's yes. The runner never prompts.
        if case .sendCommitments = action { Task { _ = try? await EventKitPhoneActionStore().requestReminders() } }
    }
}

/// One action in the rule: tile, sentence, and its value as a token that opens a menu.
struct RuleActionBlock: View {
    @Binding var action: RuleAction
    var ruleTitle: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        HStack(spacing: 10) {
            RuleTile(symbol: action.kind.symbol, tint: action.kind.tint, size: 26)
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                Text(action.sentence)
                if case .recapTemplate = action { RuleRecapTemplateToken(action: $action, ruleTitle: ruleTitle) }
                else if case .notify = action { RuleNotifyToken(action: $action) }
                else if case .sendToAgent = action { RuleAgentToken(action: $action) }
                else if let token = action.token { RuleToken(action: $action, value: token) }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
    }
}

/// A tappable value inside an action's sentence, like Shortcuts' blue tokens.
struct RuleToken: View {
    @Binding var action: RuleAction
    let value: String
    var body: some View {
        Menu {
            switch action {
            case .pauseFor(let raw):
                Picker("Length", selection: Binding(get: { CapturePauseLength(rawValue: raw) ?? .oneHour }, set: { action = .pauseFor($0.rawValue) })) {
                    ForEach(CapturePauseLength.allCases, id: \.self) { Text($0.tokenTitle).tag($0) }
                }
            case .keepPrivate(let level):
                Picker("Level", selection: Binding(get: { level }, set: { action = .keepPrivate($0) })) {
                    ForEach(RulePrivateLevel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            case .transcribeWith(let id):
                Picker("Transcriber", selection: Binding(get: { id }, set: { action = .transcribeWith($0) })) {
                    ForEach(TranscriberSettings.Choice.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
            case .addToFolder(let uid):
                Picker("Folder", selection: Binding(get: { uid }, set: { action = .addToFolder($0) })) {
                    let folders = RoutineFilingChoices.folders()
                    if folders.isEmpty { Text("No folders yet").tag(uid) }
                    ForEach(folders, id: \.uid) { Text($0.name).tag($0.uid) }
                }
            case .colorTag(let raw):
                Picker("Tag", selection: Binding(get: { raw }, set: { action = .colorTag($0) })) {
                    ForEach(ColorTag.allCases) { Text(RoutineFilingChoices.tagName($0)).tag($0.rawValue) }
                }
            case .addTopic(let title):
                // A renamed or merged topic shows (and saves) under its current title.
                let current = RoutineFilingChoices.topicTitle(title) ?? title
                Picker("Topic", selection: Binding(get: { current }, set: { action = .addTopic($0) })) {
                    let topics = RoutineFilingChoices.topics()
                    if topics.isEmpty { Text("No topics yet").tag(current) }
                    ForEach(topics.contains(current) || current.isEmpty ? topics : [current] + topics, id: \.self) { Text($0).tag($0) }
                }
            case .sendCommitments(let raw):
                Picker("Send", selection: Binding(get: { RoutineRemindersScope(raw: raw) }, set: { action = .sendCommitments($0.rawValue) })) {
                    ForEach(RoutineRemindersScope.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            case .markImportance(let mark):
                Picker("Mark", selection: Binding(get: { mark }, set: { action = .markImportance($0) })) {
                    Text("Matters").tag(ConversationImportance.matters)
                    Text("Not Important").tag(ConversationImportance.noise)
                }
            case .recapModel(let id):
                Picker("Model", selection: Binding(get: { id }, set: { action = .recapModel($0) })) {
                    let offered = RoutineRecapModels.offered
                    ForEach(offered.contains(id) || !RoutineRecapModels.allowed(id) ? offered : offered + [id], id: \.self) {
                        Text(AIModels.fullTitle(model: $0)).tag($0)
                    }
                }
            default:
                EmptyView()
            }
        } label: {
            Text(value).fontWeight(.semibold).foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                .frame(minHeight: 44)
        }
        .accessibilityLabel(action.sentence.trimmingCharacters(in: CharacterSet(charactersIn: ":")))
        .accessibilityValue(value)
    }
}

/// Screen 5: Add Action, searchable and grouped. Actions that don't fit the rule's moment are greyed with one
/// footer line; actions whose slice hasn't landed are not listed.
struct RuleAddActionSheet: View {
    let moment: RuleMoment
    /// A Recap Is Written step: its own Filing actions only.
    var filing = false
    let existing: [RuleAction]
    let pick: (RuleActionKind) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List { RecapRows {
                let recording = shown.filter { !$0.isAfterwards && !$0.isFiling }, afterwards = shown.filter(\.isAfterwards)
                if !recording.isEmpty { Section("Recording") { ForEach(recording) { row($0) } } }
                let filed = shown.filter(\.isFiling)
                if !filed.isEmpty { Section("Filing") { ForEach(filed) { row($0) } } }
                if !afterwards.isEmpty {
                    Section {
                        ForEach(afterwards) { row($0) }
                    } header: { Text("Afterwards") } footer: {
                        if let footer { Text(footer) }
                    }
                } else if let footer {
                    Section { } footer: { Text(footer) }
                }
            } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
            .searchable(text: $query, prompt: "Search Actions")
            .navigationTitle("Add Action").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
        }
    }
    private var shown: [RuleActionKind] {
        let query = query.trimmingCharacters(in: .whitespaces)
        // A filing step lists only filing actions; every other step lists none of them.
        return RuleActionKind.listedKinds.filter { $0.isFiling == filing && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }
    }
    private func added(_ kind: RuleActionKind) -> Bool { existing.contains { $0.kind == kind } }
    private func row(_ kind: RuleActionKind) -> some View {
        let enabled = kind.fits(moment) && !added(kind)
        let note: String? = added(kind) ? "Added" : nil
        return Button { pick(kind); dismiss() } label: {
            RulePickRow(symbol: kind.symbol, tint: kind.tint, title: kind.title, trailing: note, enabled: enabled)
        }
        .buttonStyle(.plain).disabled(!enabled)
    }
    /// Shown when a working action is greyed only because of the moment.
    private var footer: String? {
        guard !filing, RuleActionKind.listedKinds.contains(where: { !$0.isFiling && !$0.fits(moment) }) else { return nil }
        return moment == .while ? "Greyed actions need a “when” rule." : "Greyed actions need a “while” rule."
    }
}

/// A condition's own page, opened from Only if.
struct RuleConditionEditor: View {
    @Binding var condition: RuleCondition
    let calendarSource: RuleCalendarSource?
    @StateObject private var placeSelection: PlaceRuleSelection
    init(condition: Binding<RuleCondition>, calendarSource: RuleCalendarSource?) {
        _condition = condition; self.calendarSource = calendarSource
        var place = RecordingRuleEditor.blankPlace
        if case .place(_, let existing, _) = condition.wrappedValue { place = existing }
        _placeSelection = StateObject(wrappedValue: PlaceRuleSelection(place: place))
    }
    var body: some View {
        Form { RecapRows {
            switch condition {
            case .days(let weekdays):
                Section { DayCircles(weekdays: Binding(get: { weekdays }, set: { condition = .days($0) })) }
            case .timeRange(let start, let end):
                Section {
                    MinutesPicker(title: "From", minutes: Binding(get: { start }, set: { condition = .timeRange(start: $0, end: end) }))
                    MinutesPicker(title: "To", minutes: Binding(get: { end }, set: { condition = .timeRange(start: start, end: $0) }))
                }
            case .place(let id, let place, let inside):
                Section {
                    Picker("Where", selection: Binding(get: { inside }, set: { condition = .place(id: id, place, inside: $0) })) {
                        Text("At").tag(true)
                        Text("Not At").tag(false)
                    }.pickerStyle(.segmented)
                }
                PlaceRuleFields(selection: placeSelection)
            case .calendarEvent(let match):
                CalendarRuleFields(rule: Binding(get: { match }, set: { condition = .calendarEvent($0) }), source: calendarSource, padding: false)
            case .calendarBusy(let ids, let titles):
                CalendarChecklist(pick: Binding(get: { CalendarPick(ids: ids, titles: titles) },
                                                set: { condition = .calendarBusy(calendarIDs: $0.ids, calendarTitles: $0.titles) }),
                                  source: calendarSource)
            case .focus(let focus, let on):
                Section {
                    Picker("Focus", selection: Binding(get: { on }, set: { condition = .focus(focus, on: $0) })) {
                        Text("On").tag(true)
                        Text("Off").tag(false)
                    }.pickerStyle(.segmented)
                }
                FocusRuleFields(focus: Binding(get: { focus }, set: { condition = .focus($0, on: on) }))
            default:
                Text("Coming soon").foregroundStyle(.secondary)
            }
        } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
        .navigationTitle(condition.kind.title).navigationBarTitleDisplayMode(.inline)
        .onChange(of: placeSelection.place) { _, place in
            guard placeSelection.canSave, case .place(let id, let current, let inside) = condition, current != place else { return }
            condition = .place(id: id, place, inside: inside)
        }
    }
}

/// Which Focus, from the ones iOS ships with or a name of the owner's own. iOS never tells an app which Focus is on,
/// so the footer says how to attach Recap's Focus filter (`RecapFocusFilter`) to it once.
struct FocusRuleFields: View {
    @Binding var focus: RuleFocus
    @State private var other: Bool
    init(focus: Binding<RuleFocus>) {
        _focus = focus
        _other = State(initialValue: !RuleFocus.standardNames.contains(focus.wrappedValue.name))
    }
    var body: some View {
        Section {
            Picker("Focus", selection: Binding(get: { other ? "" : focus.name }, set: { name in
                other = name.isEmpty
                focus = .named(name)
            })) {
                ForEach(RuleFocus.standardNames, id: \.self) { Text($0).tag($0) }
                Text("Other").tag("")
            }
            if other {
                TextField("Focus Name", text: Binding(get: { focus.name }, set: { focus = .named($0) }))
                    .textInputAutocapitalization(.words).autocorrectionDisabled()
            }
        } footer: {
            let name = focus.name.trimmingCharacters(in: .whitespaces)
            Text("In Settings › Focus › \(name.isEmpty ? "your Focus" : name), tap Add Filter, choose Recap, then pick \(name.isEmpty ? "the same name" : name). Recap only knows a Focus that has this filter.")
        }
    }
}

private struct TimeRuleFields: View {
    @Binding var window: TimeWindowRule
    var body: some View {
        Section {
            DayCircles(weekdays: $window.weekdays)
            MinutesPicker(title: "From", minutes: $window.start)
            MinutesPicker(title: "To", minutes: $window.end)
        }
    }
}

/// The week as tappable letters, starting on the locale's first weekday.
struct DayCircles: View {
    @Binding var weekdays: Set<Int>
    private let calendar = Calendar.current
    var body: some View {
        HStack(spacing: 2) {
            ForEach(orderedDays, id: \.self) { day in
                let on = weekdays.contains(day)
                Button {
                    if on { weekdays.remove(day) } else { weekdays.insert(day) }
                } label: {
                    // At the largest text sizes the letter shrinks to fit its circle; VoiceOver reads the full day name.
                    Text(calendar.veryShortWeekdaySymbols[day - 1]).font(.subheadline.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.3).padding(6)
                        .foregroundStyle(on ? Color.white : Color.primary)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(on ? Color.accentColor : Color(uiColor: .tertiarySystemFill)))
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(calendar.weekdaySymbols[day - 1])
                    .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
    private var orderedDays: [Int] { (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 } }
}

/// A wall-clock time stored as minutes after midnight.
struct MinutesPicker: View {
    let title: String
    @Binding var minutes: Int
    private let calendar = Calendar.current
    var body: some View {
        DatePicker(title, selection: Binding(get: {
            calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
        }, set: { date in
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }), displayedComponents: .hourAndMinute)
    }
}

struct PlaceRuleAuthorizationNotice: View {
    let message: String
    var openSettings: () -> Void = {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
    var body: some View {
        Text(message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
        Button("Open Settings", action: openSettings).frame(minHeight: 44)
    }
}

struct PlaceRuleFields: View {
    @ObservedObject private var authorization = PlaceRuleAuthorization.shared
    @ObservedObject var selection: PlaceRuleSelection
    @State private var camera: MapCameraPosition = .automatic
    private let radii: [Double] = [100, 200, 500, 1000]
    init(selection: PlaceRuleSelection, authorization: PlaceRuleAuthorization = .shared) {
        self.selection = selection
        self.authorization = authorization
    }
    var body: some View {
        Section {
            MapReader { proxy in
                Map(position: $camera) {
                    if authorization.state.canLocate { UserAnnotation() }
                    if let center = selection.center {
                        MapCircle(center: center, radius: selection.place.radius).foregroundStyle(.blue.opacity(0.2)).stroke(.blue, lineWidth: 2)
                        Marker(selection.place.name.isEmpty ? "Place" : selection.place.name, coordinate: center)
                    }
                }
                .mapControls {
                    if authorization.state.canLocate { MapUserLocationButton() }
                }
                .onTapGesture { point in
                    if let coordinate = proxy.convert(point, from: .local) { Task { await selection.pick(coordinate) } }
                }
            }
            .frame(height: 200).listRowInsets(EdgeInsets())
            .task { authorization.refresh(); await selection.open(authorized: authorization.state.canLocate); moveCamera() }
            .onChange(of: authorization.state.canLocate) { _, allowed in
                Task { await selection.open(authorized: allowed); moveCamera() }
            }
            .onChange(of: selection.cameraRevision) { moveCamera() }
            // The native map is an accessibility container, so a label alone never reaches VoiceOver.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(selection.center == nil ? "Map. Use Search or Use current location to pick a place." : "Map. \(selection.place.name) picked. Use Search or Use current location to choose a different place.")
            if let message = authorization.state.editorAccuracyNotice {
                PlaceRuleAuthorizationNotice(message: message)
            }
            // Use one search field: the keyboard's Search key runs it without a second search row.
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search Places", text: $selection.query).accessibilityLabel("Search").submitLabel(.search)
                    .onSubmit { Task { await selection.search() } }.autocorrectionDisabled()
                if selection.searching { ProgressView().accessibilityLabel("Searching") }
            }
            ForEach(selection.results) { result in
                Button(result.name) { selection.select(result) }.frame(minHeight: 44)
            }
            Button(selection.locating ? "Finding you…" : "Use current location", systemImage: "location") {
                Task { await selection.useCurrent() }
            }.disabled(selection.locating)
            if let message = selection.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        Section {
            TextField("Name", text: $selection.place.name).accessibilityLabel("Name")
            Picker("Radius", selection: $selection.place.radius) {
                ForEach(radii, id: \.self) { Text(Measurement(value: $0, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))).tag($0) }
            }
        }
    }
    private func moveCamera() {
        if let region = selection.cameraRegion { camera = .region(region) }
    }
}

/// A calendar match: which calendars, title words, invitees, location and kind, the trigger's lead and tail,
/// and the events it would catch this week.
private struct CalendarRuleFields: View {
    @Binding var rule: CalendarRule
    let source: RuleCalendarSource?
    /// A trigger can start early and run late; a condition is just the event.
    var padding = true
    @State private var words = ""
    @State private var people = ""
    @State private var invitees: [String] = []
    @State private var upcoming: [RuleCalendarEvent] = []
    @State private var loaded = false
    var body: some View {
        // One write: `rule` reads a value captured when the view was built, so two writes would undo the first.
        CalendarChecklist(pick: Binding(get: { CalendarPick(ids: rule.calendarIDs, titles: rule.calendarTitles) },
                                        set: { pick in
                                            var updated = rule
                                            updated.calendarIDs = pick.ids; updated.calendarTitles = pick.titles
                                            rule = updated
                                        }),
                          source: source)
        sync(Section {
            LabeledContent("Title Has") {
                TextField("Any Title", text: $words).multilineTextAlignment(.trailing).autocorrectionDisabled()
                    .accessibilityIdentifier("calendarRule.words")
            }
            LabeledContent("With") {
                TextField("Anyone", text: $people).multilineTextAlignment(.trailing).autocorrectionDisabled()
                    .textContentType(.name).accessibilityIdentifier("calendarRule.with")
            }
            if !suggestions.isEmpty {
                Menu {
                    ForEach(suggestions, id: \.self) { name in Button(name) { add(name) } }
                } label: { Label("Add Someone from Your Calendar", systemImage: "person.crop.circle.badge.plus") }
            }
            LabeledContent("Where") {
                TextField("Anywhere", text: $rule.place).multilineTextAlignment(.trailing).autocorrectionDisabled()
                    .accessibilityIdentifier("calendarRule.where")
            }
            Picker("Kind", selection: $rule.kind) {
                ForEach(CalendarEventKind.allCases) { Text($0.title).tag($0) }
            }
        } header: { Text("Event") } footer: {
            Text("Separate several words or people with commas; any one counts. All-day events, cancelled ones and ones you declined never count.")
        })
        if padding {
            Section {
                Stepper(value: $rule.leadMinutes, in: 0...60, step: 5) { LabeledContent("Start Early", value: "\(rule.leadMinutes) min") }
                Stepper(value: $rule.tailMinutes, in: 0...60, step: 5) { LabeledContent("Run Late", value: "\(rule.tailMinutes) min") }
            }
        }
        if let source, source.authorized {
            Section("Matches This Week") {
                let matches = upcoming.filter { rule.matches($0) }
                if matches.isEmpty {
                    Text(loaded ? "No events match in the next 7 days." : "Looking…").foregroundStyle(.secondary)
                } else {
                    ForEach(matches.prefix(8), id: \.id) { event in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.title.isEmpty ? "Untitled Event" : event.title)
                            Text(Self.when(event)).font(.footnote).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine)
                    }
                    if matches.count > 8 { Text("And \(matches.count - 8) more").foregroundStyle(.secondary) }
                }
            }
        }
    }
    /// Loads once and keeps the comma fields and the rule in step.
    private func sync<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                words = CalendarRule.split(rule.titleWord).joined(separator: ", ")
                people = rule.with.joined(separator: ", ")
                load()
            }
            .onChange(of: words) { _, text in
                let joined = CalendarRule.split(text).joined(separator: ", ")
                if joined != rule.titleWord { rule.titleWord = joined }
            }
            .onChange(of: people) { _, text in
                let list = CalendarRule.split(text)
                if list != rule.with { rule.with = list }
            }
    }
    /// Invitees from the last 60 days and the next 30, most frequent first, not already chosen.
    private var suggestions: [String] {
        let chosen = Set(CalendarRule.split(people).map { $0.lowercased() })
        return invitees.filter { !chosen.contains($0.lowercased()) }.prefix(12).map { $0 }
    }
    private func add(_ name: String) {
        let list = CalendarRule.split(people) + [name]
        people = list.joined(separator: ", ")
    }
    private func load() {
        guard let source, source.authorized else { loaded = true; return }
        let now = Date()
        upcoming = source.events(from: now, to: now.addingTimeInterval(7 * 86_400)).sorted { $0.start < $1.start }
        var counts: [String: Int] = [:]
        for event in source.events(from: now.addingTimeInterval(-60 * 86_400), to: now.addingTimeInterval(30 * 86_400)) {
            // Names only; an email stands in when the invitee has no name.
            let names = event.attendees.filter { !$0.contains("@") }
            for name in (names.isEmpty ? event.attendees : names) { counts[name, default: 0] += 1 }
        }
        invitees = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        loaded = true
    }
    static func when(_ event: RuleCalendarEvent) -> String {
        let day = event.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        let start = event.start.formatted(date: .omitted, time: .shortened)
        let end = event.end.formatted(date: .omitted, time: .shortened)
        return "\(day), \(start) to \(end)"
    }
}

/// Which calendars count; none picked means any calendar.
struct CalendarChecklist: View {
    /// Ids and titles in one binding, so a tap saves both together.
    @Binding var pick: CalendarPick
    let source: RuleCalendarSource?
    @State private var calendars: [RuleCalendarInfo] = []
    @State private var asked = false
    var body: some View {
        Section("Calendars") {
            if calendars.isEmpty {
                LabeledContent("Calendars", value: pick.titles.isEmpty ? "Any" : pick.titles.joined(separator: ", "))
                if let source, !source.authorized {
                    Button("Choose calendars") {
                        Task { @MainActor in asked = true; _ = await source.requestAccess(); calendars = source.calendars() }
                    }
                    if asked { Text("Allow calendar access in iPhone Settings.").font(.footnote).foregroundStyle(.secondary) }
                }
            } else {
                ForEach(calendars) { calendar in
                    let on = pick.ids.contains(calendar.id)
                    Button { pick = pick.toggling(calendar, known: calendars) } label: {
                        HStack {
                            Text(calendar.title).foregroundStyle(.primary)
                            Spacer()
                            if on { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .onAppear { calendars = source?.calendars() ?? [] }
    }
}

/// Notify Me's text: a token that opens a text field, like Shortcuts' text tokens. Empty sends the recap's title.
struct RuleNotifyToken: View {
    @Binding var action: RuleAction
    @State private var editing = false
    @State private var draft = ""
    var body: some View {
        Button {
            if case .notify(let text) = action { draft = text }
            editing = true
        } label: {
            Text(action.token ?? "").fontWeight(.semibold).foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.borderless)
        .alert("Notification", isPresented: $editing) {
            TextField("The recap’s title", text: $draft)
            Button("Cancel", role: .cancel) {}
            Button("Done") { action = .notify(draft.trimmingCharacters(in: .whitespacesAndNewlines)) }
        } message: {
            Text("Leave it empty to show the new recap’s title.")
        }
    }
}

/// A Recap Is Written's match: words, people and place, all optional (like a calendar step's fields).
struct ConversationMatchFields: View {
    @Binding var match: ConversationMatch
    @State private var people = ""
    var body: some View {
        Section {
            TextField("Any words, separated by commas", text: $match.words)
                .textInputAutocapitalization(.never)
        } header: { Text("Recap Mentions") } footer: {
            Text("Matches the recap’s title and summary. Any one word is enough. Leave it empty for every recap.")
        }
        Section {
            TextField("Names, separated by commas", text: $people)
                .onChange(of: people) { _, text in
                    match.with = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                }
            TextField("Place name", text: $match.place)
        } header: { Text("With and Where") } footer: {
            Text("With uses the names voices are tagged with. Where uses the conversation’s named place.")
        }
        .onAppear { people = match.with.joined(separator: ", ") }
    }
}

/// Apply to Earlier Recaps: files the conversations from before a filing step, once, and Undo takes back only what
/// the step added. New conversations are filed as their recaps arrive, so the two never overlap.
struct RoutinePastFilingSection: View {
    let rule: RecordingRule
    @State private var saved = false
    @State private var matches: [Int64] = []
    @State private var filed = 0
    @State private var working = false
    @State private var confirming = false
    @State private var confirmingUndo = false

    var body: some View {
        Section {
            Button(applyTitle, systemImage: "clock.arrow.circlepath") { confirming = true }
                .frame(minHeight: 44)
                .disabled(!saved || working || matches.isEmpty || !rule.isComplete)
            if filed > 0 {
                Button(filed == 1 ? "Undo Filing on 1 Conversation" : "Undo Filing on \(filed) Conversations",
                       systemImage: "arrow.uturn.backward", role: .destructive) { confirmingUndo = true }
                    .frame(minHeight: 44).disabled(working)
            }
        } header: { Text("Earlier Recaps") } footer: {
            Text(saved ? "Files matching earlier recaps once. Nothing is sent."
                       : "Save the step to apply it to earlier recaps.")
        }
        .task(id: rule) { await refresh() }
        .confirmationDialog(applyTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button(matches.count == 1 ? "File 1 Conversation" : "File \(matches.count) Conversations") { Task { await apply() } }
        } message: { Text("You can undo this here.") }
        .confirmationDialog("Undo Filing", isPresented: $confirmingUndo, titleVisibility: .visible) {
            Button("Undo Filing", role: .destructive) { Task { await undo() } }
        } message: { Text("Folders, tags and marks you added yourself stay.") }
    }

    private var applyTitle: String {
        switch matches.count {
        case 0: "No Earlier Recaps Match"
        case 1: "Apply to 1 Earlier Recap"
        default: "Apply to \(matches.count) Earlier Recaps"
        }
    }

    private var database: RecapDatabase? { try? RecapStorage.shared.get().database }

    private func refresh() async {
        guard let database else { return }
        let rule = rule
        let state = try? await Task.detached(priority: .utility) {
            try database.queue.read { db -> (Bool, [Int64], Int) in
                let saved = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM rule WHERE id=?)", arguments: [rule.id.uuidString.lowercased()]) == true
                return (saved, saved ? try RoutineFiling.pastMatches(db, rule: rule) : [], try RoutineFiling.filedCount(db, rule: rule.id))
            }
        }.value
        guard let state else { return }
        (saved, matches, filed) = state
    }

    private func apply() async {
        guard let database else { return }
        working = true
        let rule = rule, ids = matches, now = Int64(Date().timeIntervalSince1970 * 1000)
        _ = try? await Task.detached(priority: .userInitiated) {
            try database.queue.write { try RoutineFiling.applyToPast($0, rule: rule, conversations: ids, now: now) }
        }.value
        await refresh()
        working = false
    }

    private func undo() async {
        guard let database else { return }
        working = true
        let id = rule.id
        _ = try? await Task.detached(priority: .userInitiated) { try database.queue.write { try RoutineFiling.undo($0, rule: id) } }.value
        await refresh()
        working = false
    }
}
