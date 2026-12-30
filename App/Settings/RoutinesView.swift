import SwiftUI
import ImagePlayground
import UIKit

// The Shortcuts-style library shows routine cards under an Ideas gallery. A routine holds steps,
// each backed by a recording rule and edited with the rule sheet.

extension RoutineColor {
    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .gray: .gray
        }
    }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

extension RoutineInfo {
    var tint: Color { look.tint }
}
extension IconLook {
    var tint: Color { (RoutineColor(rawValue: color) ?? .blue).color }
}

/// Pictures made with Image Playground: small PNGs in Application Support (so they ride in the device backup), named
/// by a fresh id. Rows only hold the name, so Ask and the mirror never carry image bytes. Routines and templates each
/// have their own folder, because each sweeps away the pictures it no longer uses.
struct PictureStore {
    let folderName: String
    static let routines = PictureStore(folderName: "RoutineIcons")
    static let templates = PictureStore(folderName: "TemplateIcons")
    var folder: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let folder = base.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    /// Copies a made picture in at icon size; returns its name.
    func save(from url: URL) -> String? {
        guard let folder, let source = UIImage(contentsOfFile: url.path) else { return nil }
        let side: CGFloat = 180
        let format = UIGraphicsImageRendererFormat.default(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = max(side / source.size.width, side / source.size.height)
            let size = CGSize(width: source.size.width * scale, height: source.size.height * scale)
            source.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
        guard let data = image.pngData() else { return nil }
        let name = UUID().uuidString.lowercased() + ".png"
        do { try data.write(to: folder.appendingPathComponent(name), options: .atomic) } catch { return nil }
        return name
    }
    /// Removes pictures nothing saved uses (replaced, deleted, or made and then cancelled).
    func sweep(keeping names: Set<String>) {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for file in files where !names.contains(file) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(file)) }
    }
    func image(_ name: String?) -> UIImage? {
        guard let name, !name.contains("/"), let folder else { return nil }
        return UIImage(contentsOfFile: folder.appendingPathComponent(name).path)
    }
}

/// The routine's picture if it has one, else its symbol, on its colour.
struct RoutineIcon: View {
    let info: RoutineInfo
    var side: CGFloat
    var body: some View { LookIcon(look: info.look, store: .routines, side: side) }
}

/// A picture if there is one, else the symbol, on its colour.
struct LookIcon: View {
    let look: IconLook
    let store: PictureStore
    var side: CGFloat
    var body: some View {
        Group {
            if let image = store.image(look.image) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: look.symbol).font(.system(size: side * 0.47, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(look.tint.gradient)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.25, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// A ready-made routine the Ideas gallery offers. Tapping one opens the routine builder filled in, so the owner only
/// picks what the idea can't know (which place is the gym) and saves. Only triggers and actions that work today.
struct RoutineIdea: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    /// Account setting key: comma-separated ids of ideas marked Not Interested.
    static let dismissedKey = "routines.dismissedIdeas"
    let symbol: String
    let color: RoutineColor
    let steps: () -> [RecordingRule]

    /// The first few tiles of its steps, trigger then actions, for the gallery card.
    var tileSymbols: [String] {
        var symbols: [String] = []
        for step in steps() {
            symbols.append(step.triggerKind.symbol)
            symbols.append(contentsOf: step.actions.map { $0.kind.symbol })
        }
        return Array(symbols.prefix(4))
    }

    func routine() -> Routine {
        Routine(info: RoutineInfo(id: UUID(), name: name, symbol: symbol, color: color.rawValue), steps: steps())
    }

    private static func place(_ name: String) -> PlaceRule { PlaceRule(name: name, latitude: .nan, longitude: .nan, radius: 200) }

    static let all: [RoutineIdea] = [
        RoutineIdea(id: "gym", name: "Gym", subtitle: "Pause when I arrive, resume when I leave",
                    symbol: "figure.strengthtraining.traditional", color: .green) {
            let gym = place("Gym")
            return [RecordingRule(trigger: RuleTrigger(thing: .place(gym), moment: .starts), actions: [.pauseFor(CapturePauseLength.oneHour.rawValue)]),
                    RecordingRule(trigger: RuleTrigger(thing: .place(gym), moment: .ends), actions: [.start])]
        },
        RoutineIdea(id: "appointments", name: "Appointments", subtitle: "Don’t record during doctor or dentist visits",
                    symbol: "cross.case.fill", color: .red) {
            [RecordingRule(trigger: RuleTrigger(thing: .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "Doctor, Dentist",
                                                                             leadMinutes: 5, tailMinutes: 5)), moment: .while),
                           actions: [.dontRecord])]
        },
        RoutineIdea(id: "work", name: "Work", subtitle: "Meeting template and a bookmark at work",
                    symbol: "briefcase.fill", color: .teal) {
            let work = place("Work")
            return [RecordingRule(trigger: RuleTrigger(thing: .place(work), moment: .while), actions: [.recapTemplate("")]),
                    RecordingRule(trigger: RuleTrigger(thing: .place(work), moment: .starts), actions: [.bookmark])]
        },
        RoutineIdea(id: "night", name: "Night", subtitle: "Don’t record from 10 PM to 7 AM",
                    symbol: "moon.fill", color: .indigo) {
            [RecordingRule(trigger: RuleTrigger(thing: .time(TimeWindowRule(weekdays: Set(1...7), start: 22 * 60, end: 7 * 60)), moment: .while),
                           actions: [.dontRecord])]
        },
    ]
}

/// The routine sheet a list tap, an idea or + opens.
struct RoutineDraft: Identifiable {
    let id = UUID()
    var routine: Routine
    var isNew: Bool
    static func blank() -> RoutineDraft {
        RoutineDraft(routine: Routine(info: RoutineInfo(id: UUID(), name: "", symbol: "bolt.fill", color: RoutineColor.blue.rawValue), steps: []), isNew: true)
    }
}

/// One routine in the library: its colour, symbol, name, one quiet line and its switch.
struct RoutineCard: View {
    let routine: Routine
    let line: String
    @Binding var enabled: Bool
    let open: () -> Void
    @ScaledMetric private var minHeight: CGFloat = 104
    var body: some View {
        let on = routine.enabled
        ZStack(alignment: .topTrailing) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    if routine.info.image != nil, PictureStore.routines.image(routine.info.image) != nil {
                        RoutineIcon(info: routine.info, side: 34).opacity(on ? 1 : 0.5)
                    } else {
                        Image(systemName: routine.info.symbol).font(.title2.weight(.semibold)).accessibilityHidden(true)
                    }
                    Spacer(minLength: 12)
                    Text(routine.name).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                    Text(line).font(.caption).opacity(0.85).lineLimit(3).multilineTextAlignment(.leading)
                }
                .foregroundStyle(on ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                .padding(12)
                .background(on ? AnyShapeStyle(routine.info.tint.gradient) : AnyShapeStyle(Color(.tertiarySystemFill)),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(routine.name), \(line)").accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens the routine")
            Toggle(isOn: $enabled) { Text(routine.name) }.labelsHidden()
                .scaleEffect(0.8, anchor: .topTrailing)
                .padding(10)
                .accessibilityLabel(routine.name)
        }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// A starter routine in the Ideas gallery.
struct RoutineIdeaCard: View {
    let idea: RoutineIdea
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(Array(idea.tileSymbols.enumerated()), id: \.offset) { _, symbol in
                        RuleTile(symbol: symbol, tint: idea.color.color, size: 22)
                    }
                }
                Text(idea.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(idea.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.leading)
            }
            .frame(width: 150, alignment: .topLeading).frame(minHeight: 110, alignment: .topLeading)
            .padding(11)
            .background(Color.recapGroupedCard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.quaternary, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(idea.name), \(idea.subtitle)").accessibilityAddTraits(.isButton)
        .accessibilityHint("Sets up this routine")
        .accessibilityIdentifier("routines.idea.\(idea.id)")
    }
}

/// The routine builder: the routine's symbol and name, then its steps as blocks (When, Only If, Do), then Add Step.
/// A step opens today's rule sheet; nothing is kept until Save.
struct RoutineEditor: View {
    @State private var routine: Routine
    let isNew: Bool
    let calendarSource: RuleCalendarSource?
    let onSave: (Routine) -> Void
    var onDelete: (() -> Void)?
    @State private var editingStep: RuleDraft?
    @State private var appearance = false
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss

    init(draft: RoutineDraft, calendarSource: RuleCalendarSource?, onSave: @escaping (Routine) -> Void, onDelete: (() -> Void)? = nil) {
        _routine = State(initialValue: draft.routine)
        isNew = draft.isNew; self.calendarSource = calendarSource; self.onSave = onSave; self.onDelete = onDelete
    }

    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    VStack(spacing: 10) {
                        Button { appearance = true } label: { RoutineIcon(info: routine.info, side: 64) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Icon")
                        TextField(fallbackName ?? "Routine Name", text: $routine.info.name)
                            .font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                            .submitLabel(.done)
                            .accessibilityIdentifier("routine.name")
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                ForEach(Array(routine.steps.enumerated()), id: \.element.id) { index, step in
                    Section {
                        stepRows(index: index, step: step)
                    } header: { Text(routine.steps.count > 1 ? "Step \(index + 1)" : "Step") } footer: {
                        if let missing = step.missingChoice { Text("The \(missing) this step uses was deleted.") }
                        else if !step.isComplete { Text("Add an action to finish this step.") }
                    }
                }
                Section {
                    Button("Add Step", systemImage: "plus") { editingStep = RuleDraft() }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("routine.addStep")
                } footer: {
                    Text(routine.steps.isEmpty ? "A step is a trigger and what to do." : "Each step runs on its own trigger.")
                }
                if !isNew, onDelete != nil {
                    Section {
                        Button("Delete Routine", role: .destructive) { confirmingDelete = true }.frame(minHeight: 44)
                    }
                }
            } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
            .listSectionSpacing(10)
            .navigationTitle(routine.name.isEmpty ? (isNew ? "New Routine" : "Routine") : routine.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark", role: .confirm) { save() }.disabled(!canSave)
                        .accessibilityIdentifier("routine.save")
                }
            }
            .sheet(item: $editingStep) { draft in
                RecordingRuleEditor(draft: draft, calendarSource: calendarSource, onSave: { step in
                    if let index = routine.steps.firstIndex(where: { $0.id == step.id }) { routine.steps[index] = step } else { routine.steps.append(step) }
                }, onDelete: { [id = draft.rule?.id] in withAnimation { routine.steps.removeAll { $0.id == id } } })
            }
            .sheet(isPresented: $appearance) { IconPickerSheet(look: $routine.info.look, store: .routines) }
            .confirmationDialog("Delete \(routine.name.isEmpty ? "this routine" : routine.name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Routine", role: .destructive) { onDelete?(); dismiss() }
            }
        }
    }

    @ViewBuilder private func stepRows(index: Int, step: RecordingRule) -> some View {
        let kind = step.triggerKind
        let detail = step.triggerDetail()
        Button { editingStep = RuleDraft(rule: step, isNew: false) } label: {
            HStack(spacing: 12) {
                RuleTile(symbol: kind.symbol, tint: kind.tint, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.triggerPhrase()).foregroundStyle(.primary)
                    if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Edits this step")
        .swipeActions { Button("Delete Step", role: .destructive) { routine.steps.remove(at: index) } }
        ForEach(Array(step.conditions.enumerated()), id: \.offset) { _, condition in
            let row = condition.row(locale: .current)
            Text("Only if \(row.title.lowercased()) \(row.value)").font(.subheadline).foregroundStyle(.secondary).padding(.leading, 40)
        }
        ForEach(Array(step.actions.enumerated()), id: \.offset) { actionIndex, _ in
            RuleActionBlock(action: actionBinding(index, actionIndex), ruleTitle: routine.name)
        }
    }

    private func actionBinding(_ step: Int, _ action: Int) -> Binding<RuleAction> {
        Binding(get: { routine.steps.indices.contains(step) && routine.steps[step].actions.indices.contains(action) ? routine.steps[step].actions[action] : .bookmark },
                set: { if routine.steps.indices.contains(step) && routine.steps[step].actions.indices.contains(action) { routine.steps[step].actions[action] = $0 } })
    }
    /// Like Shortcuts' "New Shortcut": a routine left unnamed is named after its first trigger, shown as the
    /// placeholder so Save never waits on a name.
    private var fallbackName: String? { routine.steps.first?.triggerKind.title }
    private var canSave: Bool {
        !routine.steps.isEmpty && routine.steps.allSatisfy(\.isComplete)
    }
    private func save() {
        var saved = routine
        saved.info.name = saved.info.name.trimmingCharacters(in: .whitespaces)
        if saved.info.name.isEmpty { saved.info.name = fallbackName ?? "Routine" }
        onSave(saved); dismiss()
    }
}

/// Like Shortcuts' icon sheet: a colour row and a grid of symbols, or a picture. Routines and templates share it.
struct IconPickerSheet: View {
    @Binding var look: IconLook
    let store: PictureStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.supportsImagePlayground) private var supportsImagePlayground
    @State private var playground = false
    static let symbols = ["sparkles", "moon.fill", "sun.max.fill", "house.fill", "briefcase.fill", "building.2.fill", "cross.case.fill",
                          "figure.strengthtraining.traditional", "figure.walk", "car.fill", "airplane", "cart.fill", "fork.knife",
                          "cup.and.saucer.fill", "book.fill", "graduationcap.fill", "music.note", "heart.fill", "person.2.fill",
                          "phone.fill", "video.fill", "calendar", "clock.fill", "location.fill", "lock.fill", "mic.slash.fill",
                          "bookmark.fill", "folder.fill", "tag.fill", "bolt.fill", "leaf.fill", "pawprint.fill"]
    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    LookIcon(look: look, store: store, side: 72).frame(maxWidth: .infinity).padding(.vertical, 4)
                    // Image Playground runs on the phone (Apple Intelligence); without it the row is not shown.
                    if supportsImagePlayground {
                        Button("Create Picture", systemImage: "apple.image.playground") { playground = true }.frame(minHeight: 44)
                    }
                    if look.image != nil {
                        Button("Use Symbol Instead", systemImage: "square.grid.2x2") { look.image = nil }.frame(minHeight: 44)
                    }
                }
                Section("Color") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 12)], spacing: 12) {
                        ForEach(RoutineColor.allCases, id: \.self) { color in
                            Button { look.color = color.rawValue } label: {
                                Circle().fill(color.color.gradient).frame(width: 36, height: 36)
                                    .overlay { if look.color == color.rawValue { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.white) } }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(color.title).accessibilityAddTraits(look.color == color.rawValue ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 6)
                }
                Section("Symbol") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 10)], spacing: 10) {
                        ForEach(Self.symbols, id: \.self) { symbol in
                            Button { look.symbol = symbol; look.image = nil } label: {
                                Image(systemName: symbol).font(.title3).frame(width: 44, height: 44)
                                    .foregroundStyle(look.symbol == symbol ? Color.white : Color.primary)
                                    .background(look.symbol == symbol ? AnyShapeStyle(look.tint.gradient) : AnyShapeStyle(Color(.tertiarySystemFill)),
                                                in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(symbol.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " "))
                            .accessibilityAddTraits(look.symbol == symbol ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 6)
                }
            } }.recapGroupedList().modifier(SettingsKeyboardDismissal())
            .navigationTitle("Icon").navigationBarTitleDisplayMode(.inline)
            .imagePlaygroundSheet(isPresented: $playground, concepts: concepts, sourceImage: nil, onCompletion: { url in
                if let name = store.save(from: url) { look.image = name }
            }, onCancellation: nil)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
    /// Starts from the routine's name and what it is about, like "Gym" or "Appointments".
    private var concepts: [ImagePlaygroundConcept] {
        let name = look.name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? [] : [.text(name)]
    }
}
