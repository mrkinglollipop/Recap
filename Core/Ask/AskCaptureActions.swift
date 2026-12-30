import Foundation
import GRDB

/// Appended entries in ASK-R's registry. All use ask_action and the shared AskActionCard.
enum AskCaptureAction: String, CaseIterable {
    case createRule = "create_recording_rule", editRule = "edit_recording_rule"
    case enableRule = "set_recording_rule_enabled", reorderRules = "reorder_recording_rules"
    case deleteRule = "delete_recording_rule", deleteHistory = "delete_recording_rule_history"
    case pause = "pause_recording", resume = "resume_recording"
    case bookmark = "add_pendant_bookmark", unbookmark = "remove_pendant_bookmark"
    var button: String {
        switch self {
        case .createRule: "Create rule"
        case .editRule: "Save rule"
        case .enableRule: "Set enabled"
        case .reorderRules: "Reorder"
        case .deleteRule, .deleteHistory: "Delete"
        case .pause: "Pause"
        case .resume: "Resume"
        case .bookmark: "Bookmark"
        case .unbookmark: "Remove bookmark"
        }
    }
    var icon: String {
        switch self {
        case .pause: "pause.circle"
        case .resume: "record.circle"
        case .bookmark, .unbookmark: "bookmark"
        default: "clock.badge.checkmark"
        }
    }
    var fields: [String] {
        switch self {
        case .createRule: ["rule"]
        case .editRule: ["rule_id", "rule"]
        case .enableRule: ["rule_id", "enabled"]
        case .reorderRules: ["rule_ids"]
        case .deleteRule: ["rule_id"]
        case .deleteHistory, .resume: []
        case .pause: ["length"]
        case .bookmark: ["time"]
        case .unbookmark: ["bookmark_id"]
        }
    }
    var definition: ProviderToolDefinition {
        let detail: String
        switch self {
        case .createRule, .editRule:
            detail = "rule is a JSON string in the read_capture_rules rule shape; omit id on create. Full replacement on edit; keep existing condition ids. Example: {\"enabled\":true,\"trigger\":{\"thing\":{\"time\":{\"_0\":{\"weekdays\":[2,3,4,5,6],\"start\":540,\"end\":1020}}},\"moment\":\"while\"},\"conditions\":[],\"actions\":[{\"dontRecord\":{}}],\"notify\":false}. Only Time/Place/Calendar, While, onlyRecord/dontRecord and live conditions. Places belong to rules: edit trigger/condition place name, latitude, longitude, radius and inside. No location lookup, permissions, unsupported actions or Notify."
        case .enableRule: detail = "enabled is true or false. Read rules first."
        case .reorderRules: detail = "rule_ids is a JSON array string containing every current rule UUID exactly once in the desired order."
        case .deleteRule: detail = "Delete one existing rule, including its saved places."
        case .deleteHistory: detail = "Delete the recording rule firing log; retain it for undo."
        case .pause: detail = "length is 15m, 1h, 4h or untilResume. Local recording pause only; no pendant command. Missed audio cannot be recovered."
        case .resume: detail = "Resume local recording. Undo restores the prior pause deadline; missed audio cannot be recovered."
        case .bookmark: detail = "Add the local bookmark a pendant tap creates; time is wall-clock milliseconds since 1970, or now. Never writes to hardware."
        case .unbookmark: detail = "Remove one local pendant bookmark id returned by read_capture_rules."
        }
        return .init(name: rawValue, description: "Propose only; nothing changes until the owner taps the confirmation card. " + detail,
                     parameters: .object(["type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, .object(["type": .string("string")])) })), "required": .array(fields.map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
    }
}

struct AskCapturePlan: Codable {
    var beforeRules: [RecordingRule]?
    var afterRules: [RecordingRule]?
    var history: [RuleFiring]?
    var beforePauses: [CapturePauseStore.AskState]?
    var afterPauses: [CapturePauseStore.AskState]?
    var length: String?
    var mark: CaptureBookmarkStore.Mark?
    var bookmarkTime: UInt64?
    var change: String
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }
}

struct AskCaptureActions {
    let database: RecapDatabase
    var rules: RecordingRuleStore = .shared
    var history: RuleFiringLog = .shared
    var pauses: CapturePauseStore? = nil
    var canPause: () -> Bool = { false }
    var didChangePause: () -> Void = {}
    var now: () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    static let lossNotice = "The paused stretch was not recorded. Undo cannot recover missed audio."

    /// Tools run on provider/device executors; published owner state belongs to the main queue.
    /// Snapshot before entering GRDB so the main queue never waits on a database writer that waits on it.
    private func ownerSnapshot() -> ([RecordingRule], [RuleFiring]) {
        if Thread.isMainThread { return (rules.rules, history.entries) }
        return DispatchQueue.main.sync { (rules.rules, history.entries) }
    }
    func read() throws -> String {
        let snapshot = ownerSnapshot()
        return try database.queue.read { db in
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let marks = try Int64.fetchAll(db, sql: "SELECT id FROM bookmark WHERE label='Pendant tap' ORDER BY time DESC,id DESC").compactMap { try CaptureBookmarkStore.read(db, id: $0) }
            return try AskTools.json(["rules": String(decoding: encoder.encode(snapshot.0), as: UTF8.self),
                                      "history": String(decoding: encoder.encode(snapshot.1), as: UTF8.self),
                                      "pauses": String(decoding: encoder.encode(CapturePauseStore.askStates(db)), as: UTF8.self),
                                      "pendant_bookmarks": String(decoding: encoder.encode(marks), as: UTF8.self)])
        }
    }
    private func validate(_ rule: RecordingRule) throws {
        func check(_ okay: Bool) throws { if !okay { throw AskRecapError.reason("Unsupported or invalid rule. Use only live While recording controls.") } }
        func days(_ value: Set<Int>) -> Bool { !value.isEmpty && value.isSubset(of: Set(1...7)) }
        func minute(_ value: Int) -> Bool { (0..<1440).contains(value) }
        func place(_ value: PlaceRule) -> Bool {
            value.latitude.isFinite && value.longitude.isFinite && value.radius.isFinite && (-90...90).contains(value.latitude) && (-180...180).contains(value.longitude) && value.radius >= 100 && [100.0, 200, 500, 1000].contains(value.radius)
        }
        try check(rule.trigger.moment == .while && !rule.notify && !rule.actions.isEmpty && rule.actions.allSatisfy { $0 == .onlyRecord || $0 == .dontRecord })
        switch rule.trigger.thing {
        case .time(let window): try check(days(window.weekdays) && minute(window.start) && minute(window.end))
        case .place(let value): try check(place(value))
        case .calendar(let match): try check((0...60).contains(match.leadMinutes) && (0...60).contains(match.tailMinutes) && match.calendarIDs.count == match.calendarTitles.count)
        default: try check(false)
        }
        var ids: Set<UUID> = [rule.id]
        for condition in rule.conditions {
            switch condition {
            case .days(let value): try check(days(value))
            case .timeRange(let start, let end): try check(minute(start) && minute(end))
            case .place(let id, let value, _): try check(place(value) && ids.insert(id).inserted)
            case .calendarBusy(let ids, let titles): try check(ids.count == titles.count)
            case .calendarEvent(let match): try check(match.calendarIDs.count == match.calendarTitles.count)
            default: try check(false)
            }
        }
    }
    /// A calendar match's With, Where and Kind, when set.
    private static func extras(_ match: CalendarRule) -> String {
        var text = ""
        if !match.with.isEmpty { text += ", with \(match.with.joined(separator: " or "))" }
        if !match.place.isEmpty { text += ", where “\(match.place)”" }
        if match.kind != .any { text += ", \(match.kind.title)" }
        return text
    }
    private func describe(_ rule: RecordingRule) -> String {
        var parts = [rule.name(), rule.enabled ? "Enabled" : "Disabled", rule.actions.map { $0 == .dontRecord ? "Don't record" : "Only record then" }.joined(separator: ", ")]
        if case .time(let value) = rule.trigger.thing { parts.append("days \(value.weekdays.sorted()), minutes \(value.start)–\(value.end)") }
        if case .place(let value) = rule.trigger.thing { parts.append("\(value.latitude), \(value.longitude), radius \(value.radius) m") }
        if case .calendar(let value) = rule.trigger.thing { parts.append("calendars \(value.calendarIDs.joined(separator: ", ")), title “\(value.titleWord)”, lead \(value.leadMinutes) min, tail \(value.tailMinutes) min" + Self.extras(value)) }
        for condition in rule.conditions {
            switch condition {
            case .days(let days): parts.append("days \(days.sorted())")
            case .timeRange(let start, let end): parts.append("minutes \(start)–\(end)")
            case .place(_, let value, let inside): parts.append("\(inside ? "Inside" : "Outside") \(value.name), \(value.latitude), \(value.longitude), radius \(value.radius) m")
            case .calendarBusy(let ids, let titles): parts.append("Busy in \(titles.joined(separator: ", ")) [\(ids.joined(separator: ", "))]")
            case .calendarEvent(let value): parts.append("During events: calendars \(value.calendarIDs.joined(separator: ", ")), title “\(value.titleWord)”" + Self.extras(value))
            default: break
            }
        }
        return parts.joined(separator: " · ")
    }
    func propose(_ action: AskCaptureAction, arguments args: [String: String], exchangeID: Int64, exchangeUID: String) throws -> String {
        let snapshot = ownerSnapshot()
        return try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
            var plan = AskCapturePlan(change: ""), title = "Recording rules", before = "", after = ""
            switch action {
            case .createRule, .editRule, .enableRule, .deleteRule, .reorderRules:
                let prior = snapshot.0
                var next = prior
                if action == .reorderRules {
                    for rule in prior { try validate(rule) }
                    guard let raw = args["rule_ids"], let ids = try? JSONDecoder().decode([UUID].self, from: Data(raw.utf8)), ids.count == prior.count, Set(ids).count == ids.count, Set(ids) == Set(prior.map(\.id)) else { throw AskActionError.badArguments }
                    next = ids.map { id in prior.first { $0.id == id }! }
                    before = prior.map { "\($0.id): \($0.name())" }.joined(separator: " → ")
                    after = next.map { "\($0.id): \($0.name())" }.joined(separator: " → ")
                } else {
                    let index = args["rule_id"].flatMap(UUID.init(uuidString:)).flatMap { id in prior.firstIndex { $0.id == id } }
                    if action != .createRule && index == nil { throw AskRecapError.reason("The rule is unavailable. Ask again.") }
                    if let index { try validate(prior[index]); title = prior[index].name(); before = describe(prior[index]) } else { before = "No rule" }
                    if action == .deleteRule { next.remove(at: index!); after = "Rule deleted" }
                    else if action == .enableRule {
                        guard let raw = args["enabled"], ["true", "false"].contains(raw) else { throw AskActionError.badArguments }
                        if raw == "true" { try validate(prior[index!]) }
                        next[index!].enabled = raw == "true"; after = describe(next[index!])
                    } else {
                        guard let raw = args["rule"], var object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { throw AskActionError.badArguments }
                        let id = index.map { prior[$0].id } ?? UUID()
                        if let supplied = object["id"] as? String, UUID(uuidString: supplied) != id, action == .editRule { throw AskActionError.badArguments }
                        object["id"] = id.uuidString
                        let rule = try JSONDecoder().decode(RecordingRule.self, from: JSONSerialization.data(withJSONObject: object))
                        try validate(rule)
                        if let index { next[index] = rule } else { next.append(rule) }
                        title = rule.name(); after = describe(rule)
                    }
                }
                plan.beforeRules = prior; plan.afterRules = next
            case .deleteHistory:
                title = "Recording rule history"; plan.history = snapshot.1
                before = "\(snapshot.1.count) entries"; after = "No history entries"
            case .pause, .resume:
                title = "Recording"; let states = try CapturePauseStore.askStates(db)
                let open = states.last { $0.isOpen(at: now()) }
                before = open?.text ?? "Recording"
                if action == .pause {
                    guard open == nil, let raw = args["length"], let length = CapturePauseLength(rawValue: raw) else { throw AskRecapError.reason("Already paused or invalid pause length.") }
                    plan.length = raw; after = length.buttonTitle
                } else {
                    guard open != nil else { throw AskRecapError.reason("Recording is already resumed.") }
                    after = "Recording"
                }
                plan.beforePauses = states
            case .bookmark:
                title = "Pendant bookmark"
                guard let raw = args["time"], let time = raw == "now" ? now() : UInt64(raw), time <= UInt64(Int64.max) else { throw AskActionError.badArguments }
                plan.bookmarkTime = time; before = "No new bookmark"
                after = "Pendant tap at " + Date(timeIntervalSince1970: Double(time) / 1000).formatted(date: .abbreviated, time: .standard)
            case .unbookmark:
                title = "Pendant bookmark"
                guard let id = args["bookmark_id"].flatMap(Int64.init), let mark = try CaptureBookmarkStore.read(db, id: id), mark.label == "Pendant tap" else { throw AskRecapError.reason("The pendant bookmark is unavailable.") }
                plan.mark = mark
                before = "Pendant tap at " + Date(timeIntervalSince1970: mark.time).formatted(date: .abbreviated, time: .standard)
                after = "Bookmark removed"
            }
            plan.change = "Before: \(before)\nAfter: \(after)"
            if action == .pause || action == .resume { plan.change += "\nUndo restores the recording state and prior pause deadline. " + Self.lossNotice }
            let uid = UUID().uuidString
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)", arguments: [uid, exchangeID, action.rawValue, title, try plan.encoded, plan.change])
            return uid
        }
    }
    private func stale() throws -> Never { throw AskRecapError.reason("The target changed or vanished. Nothing changed; ask again.") }
    private func decode(_ action: AskAction) throws -> AskCapturePlan { try JSONDecoder().decode(AskCapturePlan.self, from: Data(action.target.utf8)) }
    func apply(uid: String) throws { try mutate(uid: uid, undo: false) }
    func undo(uid: String) throws { try mutate(uid: uid, undo: true) }
    private func mutate(uid: String, undo: Bool) throws {
        var changedPause = false
        var restoredRules: [RecordingRule]?
        var restoredHistory: [RuleFiring]?
        try database.queue.write { db in
            guard let current = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=? AND state=?", arguments: [uid, undo ? "added" : "proposed"]), let action = AskCaptureAction(rawValue: current.kind) else { return }
            var plan = try decode(current)
            if let before = plan.beforeRules, let after = plan.afterRules {
                guard rules.rules == (undo ? after : before) else { try stale() }
                // Restore all fields and order through the editor's store; its controller observes the publication.
                restoredRules = undo ? before : after
            } else if let entries = plan.history {
                guard history.entries == (undo ? [] : entries) else { try stale() }
                restoredHistory = undo ? entries : []
            } else if let before = plan.beforePauses {
                guard let pauses else { throw AskRecapError.reason("Pause unavailable. Nothing changed.") }
                guard try CapturePauseStore.askStates(db) == (undo ? plan.afterPauses : before) else { try stale() }
                let time = now(), originallyPaused = before.last { $0.isOpen(at: time) }
                if !undo {
                    let open = before.last { $0.isOpen(at: time) }
                    guard (action == .pause && open == nil) || (action == .resume && open != nil) else { try stale() }
                    // Same refusal as the Pause sheet: asking again cannot help until the pendant reconnects.
                    if action == .pause && !canPause() { throw AskRecapError.reason("Pendant not connected. Nothing changed; recording was not paused.") }
                    let length = plan.length.flatMap(CapturePauseLength.init(rawValue:))
                    guard time <= UInt64(Int64.max) - (length?.milliseconds ?? 0) else { throw AskActionError.badArguments }
                    try CapturePauseStore.askSet(db, paused: action == .pause, deadline: length?.milliseconds.map { time + $0 }, observedUntil: pauses.openPause(at: time)?.observedUntil, now: time)
                    plan.afterPauses = try CapturePauseStore.askStates(db)
                } else {
                    // A deadline expiring while the card waits is a stale state, not permission to start a new pause.
                    guard let applied = plan.afterPauses else { try stale() }
                    let currentlyPaused = applied.last { $0.isOpen(at: time) }
                    guard action == .pause ? currentlyPaused != nil : originallyPaused != nil && currentlyPaused == nil else { try stale() }
                    try CapturePauseStore.askSet(db, paused: action == .resume, deadline: originallyPaused?.deadline, source: originallyPaused?.source ?? "app", observedUntil: pauses.openPause(at: time)?.observedUntil, now: time)
                }
                changedPause = true
            } else if action == .bookmark {
                if undo {
                    guard let mark = plan.mark else { try stale() }
                    try CaptureBookmarkStore.remove(db, mark: mark)
                } else {
                    guard let time = plan.bookmarkTime else { try stale() }
                    plan.mark = try CaptureBookmarkStore.add(db, at: time, label: "Pendant tap")
                }
            } else if action == .unbookmark, let mark = plan.mark {
                if undo { try CaptureBookmarkStore.restore(db, mark: mark) }
                else { try CaptureBookmarkStore.remove(db, mark: mark) }
            } else { try stale() }
            try db.execute(sql: "UPDATE ask_action SET state=?,target=?,detail=? WHERE uid=?", arguments: [undo ? "undone" : "added", try plan.encoded, (undo ? "Undone.\n" : "Applied.\n") + plan.change, uid])
        }
        if let restoredRules { rules.restore(restoredRules) }
        if let restoredHistory { history.restore(restoredHistory) }
        if changedPause { try pauses?.reloadAfterAsk(); didChangePause() }
    }
}
