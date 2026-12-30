import AppIntents

/// A Focus name for Recap's Focus filter: the Focuses iOS ships with, plus any name a routine already uses. The id
/// is `RuleFocus.key`, so it matches a routine's Focus trigger or condition however the name was typed.
struct FocusNameEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Focus"
    static var defaultQuery = FocusNameQuery()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
    init(name: String) { id = RuleFocus.key(name); self.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct FocusNameQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [FocusNameEntity] {
        let known = Dictionary(Self.all().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.map { known[$0] ?? FocusNameEntity(name: $0.capitalized) }
    }
    func suggestedEntities() async throws -> [FocusNameEntity] { Self.all() }

    /// The standard Focuses, then the owner's own names from saved routines, each once.
    static func all(rules: [RecordingRule] = RecordingRuleStore.shared.rules) -> [FocusNameEntity] {
        var names = RuleFocus.standardNames
        for rule in rules {
            if case .focus(let focus) = rule.trigger.thing { names.append(focus.name) }
            for case .focus(let focus, _) in rule.conditions { names.append(focus.name) }
        }
        var seen = Set<String>()
        return names.map(FocusNameEntity.init(name:)).filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }
}

/// Recap's Focus filter. The owner adds it to a Focus in Settings › Focus and picks that Focus's name; iOS runs it
/// when the Focus turns on (with the name) and off (with no name), which is the only way an app learns which Focus
/// is on. It reports to the routines and does nothing else, so it costs nothing between changes.
struct RecapFocusFilter: SetFocusFilterIntent {
    static var title: LocalizedStringResource = "Recap Routines"
    static var description = IntentDescription("Lets Recap’s routines know this Focus is on.")

    @Parameter(title: "Focus", description: "Pick the name of this Focus, as your routines use it.")
    var focus: FocusNameEntity?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(focus?.name ?? "Choose Focus")", subtitle: "Routines")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        RecapFocusFilter.report(focus?.id)
        return .result()
    }

    /// Tests replace it; production hands the change to the running rules.
    @MainActor static var report: (String?) -> Void = { CaptureRuntime.shared.rules?.focusChanged(to: $0) }
}
