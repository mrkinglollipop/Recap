import Foundation
import GRDB
import EventKit

/// Appended registry entry: only this enumerated, non-secret surface is writable.
/// Selection never loads catalogs, downloads models, requests access, or wakes processing.
enum AskLocalSetting: String, CaseIterable, Codable {
    case onDeviceOnly = "on_device_only", provider
    case processingModel = "processing_model", answerModel = "answer_model", favorite
    case claudeAccount = "claude_account", claudeName = "claude_name"
    case summaryEffort = "summary_effort", answerEffort = "answer_effort", claudeFallback = "claude_fallback"
    case transcriberEngine = "transcriber_engine", phoneModel = "phone_model", cloudModel = "cloud_model"
    case monthlyLimit = "monthly_limit", balanceWarning = "balance_warning", cheaperRoute = "cheaper_route"
    case eveningRecap = "evening_recap", remindersDestination = "reminders_destination"
    case pendantTap = "pendant_tap", pendantDoubleTap = "pendant_double_tap"

    var title: String {
        switch self {
        case .onDeviceOnly: return "On-device only"
        case .provider: return "AI provider"
        case .processingModel: return "Processing model"
        case .answerModel: return "Ask model"
        case .favorite: return "Favorite model"
        case .claudeAccount: return "Active Claude slot"
        case .claudeName: return "Claude slot name"
        case .summaryEffort: return "Claude summaries effort"
        case .answerEffort: return "Claude Ask effort"
        case .claudeFallback: return "OpenRouter fallback"
        case .transcriberEngine: return "Transcriber engine"
        case .phoneModel: return "Phone transcription model"
        case .cloudModel: return "Cloud transcription model"
        case .monthlyLimit: return "Monthly limit"
        case .balanceWarning: return "Low-balance warning"
        case .cheaperRoute: return "Cheaper route preference"
        case .eveningRecap: return "Evening recap preference"
        case .remindersDestination: return "Reminders destination"
        case .pendantTap: return "Pendant tap action"
        case .pendantDoubleTap: return "Pendant double-tap action"
        }
    }
}

enum AskLocalSettingsAction {
    static let name = "set_local_preference"
    static func migrate(_ db: Database) throws {
        let objects = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE tbl_name='ask_action' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
        let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='ask_action'")!
        let body = String(sql[sql.firstIndex(of: "(")!...]).replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations','set_local_preference'")
        try db.execute(sql: "CREATE TABLE aska6_action " + body)
        try db.execute(sql: "INSERT INTO aska6_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska6_action RENAME TO ask_action")
        for object in objects { try db.execute(sql: object) }
    }
    static var definition: ProviderToolDefinition {
        .init(name: name, description: "Propose one local preference. No sends, permission prompts, catalog fetches, downloads, tests or hardware writes. setting is allowlisted. target: provider for processing_model/answer_model, model id for favorite, Claude slot 1/2 for claude_name, writable list id for reminders_destination; otherwise empty. value: true/false for toggles/favorite; dollars for monthly_limit/balance_warning; slot 1/2 for claude_account; a supported model/effort/engine/action id otherwise. Reminders value is ignored; the actual list title is read locally. Nothing changes until Apply is tapped. Unknown models require the Settings picker.", parameters: .object([
            "type": .string("object"), "properties": .object([
                "setting": .object(["type": .string("string"), "enum": .array(AskLocalSetting.allCases.map { .string($0.rawValue) })]),
                "target": .object(["type": .string("string")]), "value": .object(["type": .string("string")])]),
            "required": .array(["setting", "target", "value"].map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
    }
}

struct AskLocalSettingsPlan: Codable {
    let setting: AskLocalSetting
    let target: String
    let value: String
    let before: [AccountSettings.Snapshot]
    let after: [AccountSettings.Snapshot]
    let context: [AccountSettings.Snapshot]
    let detail: String
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }
}

struct AskLocalSettingsActions {
    let database: RecapDatabase
    // Read existing permission only. Never request access or write to EventKit.
    var reminderLists: () -> [ReminderList] = {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return [] }
        return EKEventStore().calendars(for: .reminder).filter(\.allowsContentModifications)
            .map { ReminderList(id: $0.calendarIdentifier, title: $0.title) }
    }
    var phoneModelAvailable: ((ParakeetModel) -> Bool)? = nil
    private func refusal(_ text: String) -> AskRecapError { .reason(text) }
    private func plan(_ db: Database, setting: AskLocalSetting, target: String, value: String) throws -> AskLocalSettingsPlan {
        let settings = try AccountSettings(database: database)
        var changes: [String: Any] = [:], contextKeys: [String] = [], afterText = value
        func catalog(_ key: String) -> [ProviderModel] {
            guard let data = settings.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([ProviderModel].self, from: data)) ?? []
        }
        func boolean() throws -> Bool {
            guard value == "true" || value == "false" else { throw refusal("Choose a supported value and target for this local preference.") }
            afterText = value == "true" ? "On" : "Off"
            return value == "true"
        }
        func oneOf(_ choices: [String]) throws -> String {
            guard choices.contains(value) else { throw refusal("Choose a supported value and target for this local preference.") }; return value
        }
        guard [.processingModel, .answerModel, .favorite, .claudeName, .remindersDestination].contains(setting) || target.isEmpty else { throw refusal("Choose a supported value and target for this local preference.") }
        switch setting {
        case .onDeviceOnly: changes["processing.onDeviceOnly"] = try boolean()
        case .provider: changes["processing.provider"] = try oneOf(ProcessingProvider.allCases.map(\.rawValue))
        case .processingModel, .answerModel:
            guard let provider = ProcessingProvider(rawValue: target) else { throw refusal("Choose a supported value and target for this local preference.") }
            contextKeys = ["processing.provider"]
            let ask = setting == .answerModel
            let snapshot: ProviderModel?
            if let data = settings.data(forKey: ask ? "ask.modelSnapshot" : "processing.modelSnapshot.openrouter"),
               let saved = try? JSONDecoder().decode(ProviderModel.self, from: data), saved.id == value { snapshot = saved }
            else { snapshot = catalog(ask ? "ask.modelCatalog" : "processing.modelCatalog.openrouter").first { $0.id == value } ?? ProviderModel.builtInSnapshot(for: value) }
            guard provider.hasAccounts ? AIModels.vendor(of: value) == provider : provider == .xai ? value == provider.defaultModel : snapshot != nil else {
                throw refusal("Open the model picker to load and choose that model.")
            }
            if ask && provider == .openrouter && snapshot?.supportedParameters.contains("tools") != true { throw refusal("Choose a supported value and target for this local preference.") }
            if provider.hasAccounts {
                // GPT1: Claude and ChatGPT choices are read from the AI keys; Claude's own key is kept in step.
                changes[ask ? AIPreferences.askModelKey : AIPreferences.modelKey] = value
                if provider == .anthropic { changes[ask ? "ask.model.anthropic" : "processing.model.anthropic"] = value }
            } else { changes[ask ? (provider == .openrouter ? "ask.model" : "ask.model.\(target)") : "processing.model.\(target)"] = value }
            if provider == .openrouter, let snapshot {
                // Codable writes Set elements in hash order; normalize that array as well as object keys.
                let data = try JSONEncoder().encode(snapshot)
                var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                object["supportedParameters"] = snapshot.supportedParameters.sorted()
                changes[ask ? "ask.modelSnapshot" : "processing.modelSnapshot.openrouter"] = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
            }
        case .favorite:
            guard !target.isEmpty, target.count <= 160, !target.contains(where: \.isWhitespace) else { throw refusal("Choose a supported value and target for this local preference.") }
            var ids = Set(settings.object(forKey: "ask.favoriteModels") as? [String] ?? [])
            guard ids.contains(target) || ProviderModel.storedSnapshot(model: target, defaults: settings) != nil || ClaudeAPI.models.contains(target) || (catalog("ask.modelCatalog") + catalog("processing.modelCatalog.openrouter")).contains(where: { $0.id == target }) else { throw refusal("Open the model picker to choose a known favorite model.") }
            if try boolean() { ids.insert(target) } else { ids.remove(target) }
            changes["ask.favoriteModels"] = ids.sorted()
        case .claudeAccount: changes["processing.claude.active"] = try oneOf(["1", "2"])
        case .claudeName:
            guard ["1", "2"].contains(target), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.count <= 100 else { throw refusal("Choose a supported value and target for this local preference.") }
            changes["processing.claude.name.\(target)"] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        case .summaryEffort, .answerEffort:
            changes[setting == .summaryEffort ? "processing.effort.anthropic" : "ask.effort.anthropic"] = try oneOf(ClaudeAPI.efforts.map(\.rawValue))
        case .claudeFallback: changes["processing.claude.openrouterFallback"] = try boolean()
        case .transcriberEngine:
            changes["transcriber.choice"] = try oneOf(["apple", "parakeet", "cloud"])
            if value == "apple" { changes["transcriber.appleFallback"] = true }
            if value == "parakeet" { changes["transcriber.appleFallback"] = false }
            if value == "cloud", settings.string(forKey: "transcriber.choice") == "apple" { changes["transcriber.appleFallback"] = true }
        case .phoneModel:
            guard settings.string(forKey: "transcriber.choice") != "apple" else { throw refusal("Choose the Parakeet engine before changing its phone model.") }
            let id = try oneOf(ParakeetModel.allCases.map(\.rawValue))
            let model = ParakeetModel(rawValue: id)!
            let root = URL(fileURLWithPath: database.queue.path).deletingLastPathComponent().appendingPathComponent("models")
            guard phoneModelAvailable?(model) ?? model.isCached(in: root) else { throw refusal("Open Transcription to download that phone model first.") }
            changes["transcriber.phoneModel"] = id
            // Select already retained local weights; never initiate a download.
            changes["transcriber.appleFallback"] = false
            contextKeys = ["transcriber.choice"]
        case .cloudModel:
            let cached = settings.data(forKey: "transcriber.modelCatalog").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            guard value == "x-ai/grok-stt-2.0" || value == settings.string(forKey: "transcriber.model") || cached.contains(value) else { throw refusal("Open Transcription to load and choose that model.") }
            changes["transcriber.model"] = value
        case .monthlyLimit, .balanceWarning:
            guard let dollars = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
                  dollars >= (setting == .monthlyLimit ? 0.000001 : 0), dollars <= 1_000_000,
                  value.range(of: "^[0-9]+(?:\\.[0-9]{1,6})?$", options: .regularExpression) != nil else { throw refusal("Choose a supported value and target for this local preference.") }
            let micro = NSDecimalNumber(decimal: dollars * 1_000_000).int64Value
            changes[setting == .monthlyLimit ? SpendThreshold.key : "spending.balance.warning"] = NSNumber(value: micro)
            afterText = "$" + NSDecimalNumber(decimal: dollars).stringValue
        case .cheaperRoute:
            changes["processing.batch.ownerOff"] = try !boolean()
            contextKeys = [BatchRouteState.routeKey, BatchRouteState.pausedKey]
            guard settings.string(forKey: BatchRouteState.routeKey) == "verified" else { throw refusal("Open Spending to test the cheaper route first.") }
        case .eveningRecap: changes["notifications.eveningRecap.enabled"] = try boolean()
        case .remindersDestination:
            let title: String
            if target.isEmpty { title = "None" }
            else {
                guard let list = reminderLists().first(where: { $0.id == target }) else { throw refusal("Open Reminders settings to choose an available list and allow access.") }
                title = list.title
            }
            changes["handoff.reminders.listID"] = target; changes["handoff.reminders.listTitle"] = title; afterText = title
        case .pendantTap, .pendantDoubleTap:
            changes[setting == .pendantTap ? PendantButtonAction.tapKey : PendantButtonAction.doubleKey] = try oneOf(PendantButtonAction.allCases.map(\.rawValue))
            afterText = PendantButtonAction(rawValue: value)!.title
        }
        let before = try AccountSettings.snapshot(db, keys: Array(changes.keys))
        let after = try changes.keys.sorted().map { key in
            try AccountSettings.encodedSnapshot(key: key, value: changes[key]!)
        }
        var beforeText = before.filter { !$0.key.contains("Snapshot") }.map { entry in
            // SO-F: a missing or non-positive limit is No Limit (the default for new installs).
            if entry.key == SpendThreshold.key, SpendThreshold(defaults: settings).isNoLimit { return "No limit" }
            if entry.key == SpendThreshold.key || entry.key == "spending.balance.warning" {
                let amount = (settings.object(forKey: entry.key) as? NSNumber)?.int64Value ?? 5_000_000
                return String(format: "$%.6f", Double(amount) / 1_000_000).replacingOccurrences(of: "0+$", with: "", options: .regularExpression).replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
            }
            if setting == .cheaperRoute { return settings.bool(forKey: entry.key) ? "Off" : "On" }
            return AccountSettings.display(entry)
        }.joined(separator: " · ")
        switch setting {
        case .onDeviceOnly, .claudeFallback, .eveningRecap:
            beforeText = settings.bool(forKey: before[0].key) ? "On" : "Off"
        case .favorite:
            beforeText = (settings.object(forKey: "ask.favoriteModels") as? [String] ?? []).contains(target) ? "On" : "Off"
        case .remindersDestination:
            beforeText = (settings.string(forKey: "handoff.reminders.listID") ?? "").isEmpty ? "None" : (settings.string(forKey: "handoff.reminders.listTitle") ?? "Unavailable list")
        case .claudeAccount: beforeText = settings.string(forKey: "processing.claude.active") ?? "1"
        case .claudeName: beforeText = ClaudeAccounts(defaults: settings).name(target)
        case .summaryEffort, .answerEffort:
            beforeText = ClaudePreferences.effort(settings, ask: setting == .answerEffort).rawValue
        case .processingModel, .answerModel:
            let ask = setting == .answerModel
            beforeText = ProcessingProvider(rawValue: target)!.hasAccounts
                ? (ask ? AIPreferences.askModel(settings) : AIPreferences.model(settings))
                : ProcessingProvider(rawValue: target)!.selectedModel(defaults: settings, ask: ask)
        case .pendantTap, .pendantDoubleTap:
            beforeText = PendantButtonAction.preferred(event: setting == .pendantTap ? 1 : 2, settings: settings).title
        case .phoneModel:
            let old = settings.string(forKey: "transcriber.phoneModel").flatMap(ParakeetModel.init(rawValue:)) ?? .standard
            beforeText = old.title + " · Apple fallback: " + (settings.bool(forKey: "transcriber.appleFallback") ? "On" : "Off")
            afterText = ParakeetModel(rawValue: value)!.title + " · Apple fallback: Off"
        case .transcriberEngine:
            beforeText = (settings.string(forKey: "transcriber.choice") ?? "Automatic") + " · Apple fallback: " + (settings.bool(forKey: "transcriber.appleFallback") || settings.string(forKey: "transcriber.choice") == "apple" ? "On" : "Off")
            if value == "cloud", changes["transcriber.appleFallback"] != nil { afterText += " · Apple fallback: On" }
            if value != "cloud" { afterText += " · Apple fallback: " + (value == "apple" ? "On" : "Off") }
        default: break
        }
        let label = setting.title + (target.isEmpty || setting == .remindersDestination ? "" : " · " + target)
        return .init(setting: setting, target: target, value: value, before: before, after: after,
                     context: try AccountSettings.snapshot(db, keys: contextKeys),
                     detail: "\(label)\nBefore: \(beforeText)\nAfter: \(afterText)\nLocal preference only · No charge")
    }
    func propose(arguments: [String: String], exchangeID: Int64, exchangeUID: String) throws -> String {
        guard Set(arguments.keys) == Set(["setting", "target", "value"]), let setting = arguments["setting"].flatMap(AskLocalSetting.init(rawValue:)) else { throw refusal("Choose a supported value and target for this local preference.") }
        return try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
            let plan = try plan(db, setting: setting, target: arguments["target"]!, value: arguments["value"]!)
            let uid = UUID().uuidString
            try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)", arguments: [uid, exchangeID, AskLocalSettingsAction.name, setting.title, try plan.encoded, plan.detail])
            return uid
        }
    }
    /// Reads the stored switch (AccountSettings fails closed to on).
    func isOnDeviceOnly() -> Bool { (try? AccountSettings(database: database))?.bool(forKey: "processing.onDeviceOnly") ?? true }
    static func turnsOnEveningRecap(_ action: AskAction) -> Bool {
        guard action.kind == AskLocalSettingsAction.name,
              let plan = try? JSONDecoder().decode(AskLocalSettingsPlan.self, from: Data(action.target.utf8)) else { return false }
        return plan.setting == .eveningRecap && plan.value == "true"
    }
    func apply(uid: String) throws { try transition(uid: uid, undo: false) }
    func undo(uid: String) throws { try transition(uid: uid, undo: true) }
    private func transition(uid: String, undo: Bool) throws {
        try database.queue.write { db in
            guard let action = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=? AND kind=? AND state=?", arguments: [uid, AskLocalSettingsAction.name, undo ? "added" : "proposed"]) else { return }
            let shown = try JSONDecoder().decode(AskLocalSettingsPlan.self, from: Data(action.target.utf8))
            let expected = undo ? shown.after : shown.before
            guard try AccountSettings.snapshot(db, keys: expected.map(\.key)) == expected else { throw refusal("This preference changed. Ask again before applying or undoing it.") }
            if !undo {
                let fresh = try plan(db, setting: shown.setting, target: shown.target, value: shown.value)
                guard fresh.context == shown.context, fresh.after == shown.after else { throw refusal("This target changed. Ask again to review it.") }
            }
            try AccountSettings.restore(db, snapshot: undo ? shown.before : shown.after)
            if undo, shown.setting == .onDeviceOnly {
                let key = ServerProcessingMode.onDeviceOnlyKey
                let prior = try AccountSettings.object(db, forKey: key) as? NSNumber
                let root = URL(fileURLWithPath: database.queue.path).deletingLastPathComponent()
                if prior?.intValue == 2 || (prior == nil && RecapStorage.hasNewcomerMarker(root)) {
                    try AccountSettings.set(db, value: prior != nil, forKey: key)
                }
            }
            try db.execute(sql: "UPDATE ask_action SET state=?,detail=? WHERE uid=?", arguments: [undo ? "undone" : "added", shown.detail + (undo ? "\nUndone" : "\nApplied"), uid])
        }
    }
}
