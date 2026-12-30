import Foundation

/// A routine's name and look, carried on each of its steps. Steps that share `id` are one routine; a rule with none
/// is a routine of one step, named after its trigger. Old builds decode a step and ignore this, so a downgrade keeps
/// every step running as its own rule.
struct RoutineInfo: Codable, Equatable, Hashable {
    var id: UUID
    var name: String
    /// An SF Symbol name.
    var symbol: String
    /// One of `RoutineColor`'s raw values.
    var color: String
    /// A picture made with Image Playground, by file name in `PictureStore.routines`' folder. When the file is missing
    /// (another phone, a restore) the card shows the symbol.
    var image: String?
}

/// The colours a routine card can take, like Shortcuts' palette.
enum RoutineColor: String, CaseIterable, Codable {
    case red, orange, yellow, green, teal, blue, indigo, purple, pink, gray
}

/// An icon as the picker edits it: a symbol on a colour, or a picture made with Image Playground (by file name).
/// Routines and recap templates share it; `name` only seeds Image Playground.
struct IconLook: Codable, Equatable, Hashable {
    var name: String = ""
    var symbol: String
    /// One of `RoutineColor`'s raw values.
    var color: String
    var image: String?
}

extension RoutineInfo {
    var look: IconLook {
        get { IconLook(name: name, symbol: symbol, color: color, image: image) }
        set { symbol = newValue.symbol; color = newValue.color; image = newValue.image }
    }
}

/// A named group of steps with one switch. Each step is a `RecordingRule`; the routine groups, names and switches them.
struct Routine: Identifiable, Equatable {
    var info: RoutineInfo
    var steps: [RecordingRule]
    var id: UUID { info.id }
    var name: String { info.name }
    /// On while any step is on. The switch sets every step together, so a mix appears only for rules saved before.
    var enabled: Bool { steps.contains(where: \.enabled) }
    /// The steps as the store keeps them: each carries the routine's info.
    var storedSteps: [RecordingRule] { steps.map { var step = $0; step.routine = info; return step } }

    /// Groups the store's rules into routines, in the order their first step appears. A rule without routine info
    /// is its own routine whose id is the rule's id, so saving it changes nothing for the engine.
    static func group(_ rules: [RecordingRule], locale: Locale = .current) -> [Routine] {
        var order: [UUID] = []
        var byID: [UUID: Routine] = [:]
        for rule in rules {
            let info = rule.routine ?? defaultInfo(for: rule, locale: locale)
            if byID[info.id] == nil { order.append(info.id); byID[info.id] = Routine(info: info, steps: []) }
            byID[info.id]?.steps.append(rule)
        }
        return order.compactMap { byID[$0] }
    }

    /// A one-step routine for a rule saved before routines: its id is the rule's, its name the trigger's subject.
    static func defaultInfo(for rule: RecordingRule, locale: Locale = .current) -> RoutineInfo {
        RoutineInfo(id: rule.id, name: rule.routineName(locale: locale), symbol: rule.routineSymbol, color: rule.routineColor.rawValue)
    }
}

extension RecordingRule {
    /// The short name a one-step routine takes from its trigger: the place, the event word, or the time window.
    func routineName(locale: Locale = .current) -> String {
        switch trigger.thing {
        case .place(let place): return place.name.isEmpty ? "Place" : place.name
        case .calendar(let match):
            if let word = match.titleWords.first { return word.prefix(1).uppercased() + word.dropFirst() }
            return match.calendarTitles.first ?? "Calendar"
        case .time(let window):
            // Overnight windows read as Night; others take their start, like "Morning" or "Afternoon".
            if window.end < window.start { return "Night" }
            switch window.start / 60 {
            case 0..<12: return "Morning"
            case 12..<17: return "Afternoon"
            default: return "Evening"
            }
        case .focus(let focus): return focus.name
        case .carPlay: return "CarPlay"
        case .bluetooth(let device): return device ?? "Bluetooth"
        case .charging: return "Charging"
        case .pendantCharging: return "Pendant on Charger"
        case .pendantConnected: return "Pendant Connection"
        case .phoneBattery: return "Battery"
        case .pendantBattery: return "Pendant Battery"
        case .recapWritten: return "New Recaps"
        }
    }
    var routineSymbol: String {
        switch trigger.thing {
        case .time(let window): return window.end < window.start ? "moon.fill" : "clock.fill"
        case .place: return "location.fill"
        case .calendar: return "calendar"
        case .focus: return "moon.fill"
        case .carPlay: return "car.fill"
        case .bluetooth: return "headphones"
        case .charging, .pendantCharging: return "bolt.fill"
        case .pendantConnected: return "link"
        case .phoneBattery, .pendantBattery: return "battery.25"
        case .recapWritten: return "tray.full.fill"
        }
    }
    var routineColor: RoutineColor {
        switch trigger.thing {
        case .time(let window): return window.end < window.start ? .indigo : .blue
        case .place, .charging, .pendantCharging: return .green
        case .pendantConnected: return .blue
        case .calendar: return .red
        case .focus: return .purple
        case .carPlay: return .indigo
        case .bluetooth: return .teal
        case .phoneBattery, .pendantBattery: return .gray
        case .recapWritten: return .orange
        }
    }
}

extension RecordingRuleStore {
    var routines: [Routine] { Routine.group(rules) }

    /// Replaces the routine's steps in place (where its first step stood), or adds it at the end. Steps removed from
    /// the routine are deleted; their places and history entries go as a deleted rule's do.
    func save(_ routine: Routine) {
        let ids = Set(routines.first { $0.id == routine.id }?.steps.map(\.id) ?? []).union(routine.steps.map(\.id))
        var next = rules
        let at = next.firstIndex { ids.contains($0.id) } ?? next.count
        next.removeAll { ids.contains($0.id) }
        next.insert(contentsOf: routine.storedSteps, at: min(at, next.count))
        commit(next)
    }
    func setRoutineEnabled(_ id: UUID, _ enabled: Bool) {
        guard let routine = routines.first(where: { $0.id == id }) else { return }
        let ids = Set(routine.steps.map(\.id))
        commit(rules.map { rule in
            guard ids.contains(rule.id) else { return rule }
            var changed = rule; changed.enabled = enabled; return changed
        })
    }
    func deleteRoutine(_ id: UUID) {
        guard let routine = routines.first(where: { $0.id == id }) else { return }
        let ids = Set(routine.steps.map(\.id))
        commit(rules.filter { !ids.contains($0.id) })
    }
    /// Moves whole routines, keeping each routine's steps together and in order.
    func moveRoutines(fromOffsets source: IndexSet, toOffset destination: Int) {
        var list = routines
        let moving = source.sorted().map { list[$0] }
        list = list.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        list.insert(contentsOf: moving, at: destination - source.filter { $0 < destination }.count)
        commit(list.flatMap { $0.steps })
    }
}
