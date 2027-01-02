import Foundation
import GRDB
import SQLite3

private enum AskQueryLimit: Error { case exceeded }

struct AskTools {
    fileprivate struct Page {
        let tool: String
        let arguments: String
        let output: String
        let inputs: [AskContextInput]
        let refs: [String]
    }

    // Tool builders carry typed, local-only evidence beside the values they return.
    // The pager strips it before measuring or encoding any payload.
    private struct PageValue {
        let value: Any
        var inputs: [AskContextInput] = []
        var refs: [String] = []
    }
    private static let pageInputs = "__recapPageInputs"

    struct State {
        var nextRef = 1
        fileprivate var searchedMirror = false
        var refs: [String: AskStore.Anchor] = [:]
        var hostedConversations: Set<Int64> = []
        var hostedSummaryRuns: Set<Int64> = []
        /// Known personal inputs: tool refs, summaries and entity scopes the model was shown.
        var contextInputs: [AskContextInput] = []
        // Snapshot from before the current round's tool results are delivered.
        var fileInputs: [AskContextInput] = []
        var fileRefs: [String: AskStore.Anchor]?
        func personalInputs(initial: [AskContextInput]) -> [AskContextInput] {
            initial + contextInputs + refs.values.map(AskContextInput.init(anchor:))
        }
        private var inputKeys = Set<AskContextInput>()
        private var numbers: [AnchorKey: String] = [:]
        fileprivate var pages: [String: Page] = [:]
        fileprivate var referenceCatalog: [String: AskStore.Anchor] = [:]
        mutating func recordInput(_ input: AskContextInput) {
            if let start = input.startTime, let end = input.endTime, start > end { return }
            if inputKeys.insert(input).inserted { contextInputs.append(input) }
        }
        mutating func reference(_ anchor: AskStore.Anchor) -> String {
            let key = AnchorKey(anchor)
            if let existing = numbers[key] { return existing }
            let ref = "s\(nextRef)"; nextRef += 1; referenceCatalog[ref] = anchor; numbers[key] = ref
            return ref
        }
        fileprivate mutating func deliver(_ page: Page) -> String {
            for input in page.inputs { recordInput(input) }
            for ref in page.refs { refs[ref] = referenceCatalog[ref] }
            return page.output
        }
    }
    let database: RecapDatabase
    let asks: AskStore
    var timeZone: TimeZone = .autoupdatingCurrent
    var recapActions: AskRecapActions? = nil
    var captureActions: AskCaptureActions? = nil
    var phoneActions: (any PhoneActionStore)? = nil
    var defaults: AccountSettings = .standard
    /// Test seam: runs on the sql tool's own connection before it is locked down.
    var prepareSQL: ((Database) throws -> Void)? = nil
    /// How long one sql call may run before SQLite stops it (ASK-1); tests shorten it.
    var sqlSeconds: TimeInterval = AskSQLSandbox.timeLimit
    var semanticSearch: AskSemanticSearch.Search? = nil
    var hostedEligibility: HostedConversationEligibility? = nil

    var availableDefinitions: [ProviderToolDefinition] {
        guard hostedEligibility != nil else { return Self.definitions }
        // These unscoped readers cannot prove which conversations supplied their cached values.
        return Self.definitions.filter { !["sql", "read_capture_rules"].contains($0.name) }
    }
    static func writes(_ name: String) -> Bool { ["save_file", "create_reminder", "create_event"].contains(name) || AskRecapAction(rawValue: name) != nil || AskScreenRoute(rawValue: name) != nil || name == AskLocalSettingsAction.name || AskCaptureAction(rawValue: name) != nil || AskLocalAction(rawValue: name) != nil }
    static let pageCharacters = 60_000
    /// Claude's limit on strict tools in one request.
    static let maxStrictTools = 20
    /// Tools sent with `strict: true` to Claude: the reads behind almost every answer and the
    /// most common writes. Must stay at or under `maxStrictTools`; the rest rely on the local
    /// argument check in `run`.
    static let strictTools: Set<String> = ["search", "list", "read", "sql", "create_reminder", "create_event",
                                           "update_recap", "add_note", "create_follow_up", "update_follow_up", AskWebSearch.name]
    /// Cloud rounds also get Ask's own web search, which AskToolLoop runs (on-device Ask has no web).
    static let cloudDefinitions: [ProviderToolDefinition] = definitions + [AskWebSearch.definition]
    enum PersonalDefault: Equatable {
        case string(String)
        case strings([String])
    }
    /// Safe omitted defaults for personal-model reader calls. This single table drives both the
    /// personal schemas' required lists and the missing-argument normalization; paid and hosted
    /// definitions keep every property required.
    static let personalReaderDefaults: [String: [String: PersonalDefault]] = [
        "search": ["from": .string(""), "to": .string(""), "page": .string(""), "kinds": .strings([])],
        "list": ["query": .string(""), "from": .string(""), "to": .string(""), "person_id": .string(""),
                 "topic_id": .string(""), "collection_id": .string(""), "place_id": .string(""), "page": .string("")],
        "read": ["parts": .strings([]), "page": .string("")],
        "sql": ["page": .string("")]
    ]
    /// Tools that change data immediately without a confirmation card are not offered to personal models.
    static let personalExcludedTools: Set<String> = Set(["create_reminder", "create_event"]
        + AskRecapAction.allCases.filter(\.isImmediateOwnerAction).map(\.rawValue))
    private static let searchKinds = ["transcript", "summary", "item", "person", "topic", "place", "import", "file"]
    /// The same tool catalogue with safe reader fields optional for personal models.
    static let personalDefinitions: [ProviderToolDefinition] = definitions.compactMap { (tool: ProviderToolDefinition) -> ProviderToolDefinition? in
        guard !personalExcludedTools.contains(tool.name) else { return nil }
        guard let defaults = personalReaderDefaults[tool.name], case .object(var parameters) = tool.parameters,
              case .array(let required)? = parameters["required"] else { return tool }
        let optional = Set(defaults.keys)
        parameters["required"] = .array(required.filter { item in
            item.string.map { !optional.contains($0) } ?? true
        })
        var description = tool.description
        if tool.name == "search", case .object(var properties)? = parameters["properties"],
           case .object(var kinds)? = properties["kinds"], case .object(var items)? = kinds["items"] {
            items["enum"] = .array(searchKinds.map(ProviderJSON.string))
            kinds["items"] = .object(items)
            properties["kinds"] = .object(kinds)
            parameters["properties"] = .object(properties)
            description = "Find exact words or a short phrase in the library. Start with just query, e.g. {\"query\":\"Harbor Lantern Festival\"}. Omit kinds and dates unless needed. Returns transcript ref labels you can cite."
        }
        return ProviderToolDefinition(name: tool.name, description: description, parameters: .object(parameters))
    }
    /// Fill only missing safe reader fields before a personal-model call executes. Present values,
    /// wrong types, unknown keys and missing required keys are left for the shared validator.
    static func personalCall(_ call: ProviderToolCall) -> ProviderToolCall {
        guard let defaults = personalReaderDefaults[call.name],
              let data = call.arguments.data(using: .utf8), ProviderRawJSON.isObject(data),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return call }
        var changed = false
        for key in defaults.keys.sorted() where object[key] == nil {
            guard let value = defaults[key] else { continue }
            switch value {
            case .string(let text): object[key] = text
            case .strings(let items): object[key] = items
            }
            changed = true
        }
        guard changed, JSONSerialization.isValidJSONObject(object),
              let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let arguments = String(data: encoded, encoding: .utf8) else { return call }
        return ProviderToolCall(callID: call.callID, name: call.name, arguments: arguments)
    }
    static let definitions: [ProviderToolDefinition] = {
        func definition(_ name: String, _ description: String, _ strings: [String], arrays: [String] = []) -> ProviderToolDefinition {
            var properties = Dictionary(uniqueKeysWithValues: strings.map { ($0, ProviderJSON.object(["type": .string("string")])) })
            for key in arrays { properties[key] = .object(["type": .string("array"), "items": .object(["type": .string("string")])]) }
            return .init(name: name, description: description, parameters: .object(["type": .string("object"), "properties": .object(properties), "required": .array((strings + arrays).map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
        }
        return [definition("search", "Ranked search across transcript, summary, item, person, topic, place, import and file. Empty kinds means all. from/to are YYYY-MM-DD or empty; page empty initially.", ["query", "from", "to", "page"], arrays: ["kinds"]),
                definition("list", "Newest first: what is conversations, people, topics, collections, places, days, imports or files. Unused filters are empty strings.", ["what", "query", "from", "to", "person_id", "topic_id", "collection_id", "place_id", "page"]),
                definition("read", "Read a whole conversation, person, topic, place, day, import or file by id (uid for import/file). parts for conversation is transcript, summary, items; empty means all.", ["what", "id", "page"], arrays: ["parts"]),
                definition("sql", "One SQLite SELECT or WITH over the database; read-only. BLOBs report their size. Failure returns SQLite's error.", ["query", "page"]),
                AskLocalAction.createFile.definition,
                definition("create_reminder", "Create a reminder immediately with Undo. due is local YYYY-MM-DD\'T\'HH:mm or empty for no due date; list is retained for compatibility, but Recap uses the follow-ups list setting or the default list.", ["title", "due", "list"]),
                definition("create_event", "Create a calendar event immediately with Undo. start and end are local YYYY-MM-DD\'T\'HH:mm in the phone time zone; empty end means one hour after start. Uses the default calendar.", ["title", "start", "end"])] + AskRecapAction.allCases.map { action in
            guard action == .redo else { return action.definition }
            return ProviderToolDefinition(name: action.rawValue, description: "Open Improve to review cloud recap processing. conversation_id identifies the requested recap or day:YYYY-MM-DD. Ask never queues or sends cloud work; review available improvements and start on Improve.", parameters: action.definition.parameters)
        } + AskScreenRoute.allCases.map(\.definition) + [AskLocalSettingsAction.definition] + AskCaptureAction.allCases.map(\.definition) + [definition("read_capture_rules", "Read current recording rules and their full JSON shape, firing history, pause intervals and local pendant bookmark ids. Read before planning edits. No writes or hardware access.", [])] + AskLocalAction.allCases.filter { $0 != .createFile }.map(\.definition)
    }()

    func runAsync(call: ProviderToolCall, exchangeID: Int64, exchangeUID: String, state: inout State) async throws -> String {
        if call.name == "search", let semanticSearch, !state.searchedMirror,
           let data = call.arguments.data(using: .utf8), ProviderRawJSON.isObject(data),
           let arguments = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let filters = AskSemanticSearch.Filters(arguments: arguments, timeZone: timeZone) {
            state.searchedMirror = true
            let results = await semanticSearch.results(database: database, filters: filters)
            try Task.checkCancellation()
            return try run(call: call, exchangeID: exchangeID, exchangeUID: exchangeUID, state: &state, semanticResults: results)
        }
        guard call.name == "create_reminder" || call.name == "create_event" else {
            guard call.name == "sql" else { return try run(call: call, exchangeID: exchangeID, exchangeUID: exchangeUID, state: &state) }
            // ASK-1: cancelling the Swift task doesn't stop a running SQLite statement, so Ask's Cancel interrupts it too.
            let interrupt = AskSQLSandbox.Interrupt()
            var next = state
            let output = try await withTaskCancellationHandler {
                try run(call: call, exchangeID: exchangeID, exchangeUID: exchangeUID, state: &next, interrupt: interrupt)
            } onCancel: { interrupt.cancel() }
            try Task.checkCancellation()
            state = next
            return output
        }
        guard let data = call.arguments.data(using: .utf8), ProviderRawJSON.isObject(data),
              let args = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let definition = Self.definitions.first(where: { $0.name == call.name }),
              Set(args.keys) == Set(definition.parameters["required"]!.array!.compactMap(\.string)) else {
            return try Self.json(["error": "Bad arguments"])
        }
        do {
            let reminder = call.name == "create_reminder"
            let listID = defaults.string(forKey: RemindersPreferences.listID)
            let phone: any PhoneActionStore
            if let phoneActions { phone = phoneActions }
            else { phone = await EventKitPhoneActionStore() }
            let uid = try await AskActionStore(database: database).create(kind: reminder ? "reminder" : "event", title: args["title"]!,
                start: args[reminder ? "due" : "start"]!, end: reminder ? "" : args["end"]!, exchangeID: exchangeID,
                exchangeUID: exchangeUID, timeZone: timeZone, phone: phone, reminderListID: listID?.isEmpty == false ? listID : nil)
            return try Self.json(["status": "done", "uid": uid, "note": "Created. Undo is available."])
        } catch let error as AskActionError {
            return try Self.json(["error": error.localizedDescription.components(separatedBy: .newlines).first ?? "Could not create the item."])
        } catch {
            return try Self.json(["error": "Could not create the item."])
        }
    }

    /// `interrupt` stops a running sql statement when Ask is cancelled (ASK-1).
    func run(call: ProviderToolCall, exchangeID: Int64, exchangeUID: String, state: inout State,
             interrupt: AskSQLSandbox.Interrupt? = nil, semanticResults: AskSemanticSearch.Results? = nil) throws -> String {
        guard let data = call.arguments.data(using: .utf8), ProviderRawJSON.isObject(data),
              var args = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let definition = availableDefinitions.first(where: { $0.name == call.name }) else { return try Self.json(["error": "Unknown tool or bad arguments"]) }
        let required = definition.parameters["required"]!.array!.compactMap(\.string)
        guard Set(args.keys) == Set(required), required.allSatisfy({ key in
            ["parts", "kinds"].contains(key) ? args[key] is [String] : args[key] is String
        }) else {
            // Most tools are not strict, so say exactly what is expected and let Claude correct the call.
            return try Self.json(["error": "Bad arguments: pass exactly these keys, each a string (parts and kinds are arrays of strings); use empty strings for unused ones.", "expected": required.sorted()])
        }
        let page = args.removeValue(forKey: "page") as? String ?? ""
        let signature = try Self.json(args)
        if !page.isEmpty {
            guard let saved = state.pages[page], saved.tool == call.name, saved.arguments == signature else { return try Self.json(["error": "Unknown page token"]) }
            return state.deliver(saved)
        }
        do {
            if call.name == "redo_recap" {
                let uid = try AskScreenRouteStore(database: database).proposeRedo(target: args["conversation_id"] as! String, exchangeID: exchangeID, exchangeUID: exchangeUID)
                return try Self.json(["status": "proposed", "uid": uid, "note": "Only opens a screen after the owner taps Open. Nothing executes or sends; the owner acts on that screen."])
            }
            if let route = AskScreenRoute(rawValue: call.name) {
                let uid = try AskScreenRouteStore(database: database).propose(route, target: args["target"] as? String ?? "", exchangeID: exchangeID, exchangeUID: exchangeUID)
                return try Self.json(["status": "proposed", "uid": uid, "note": "Only opens a screen after the owner taps Open. Nothing executes or sends; the owner acts on that screen."])
            }
            if call.name == AskLocalSettingsAction.name {
                let uid = try AskLocalSettingsActions(database: database).propose(arguments: args.mapValues { $0 as! String }, exchangeID: exchangeID, exchangeUID: exchangeUID)
                return try Self.json(["status": "proposed", "uid": uid, "note": "Review the local preference card and tap Apply. Nothing changed."])
            }
            if call.name == "read_capture_rules" { return try (captureActions ?? AskCaptureActions(database: database)).read() }
            if let action = AskCaptureAction(rawValue: call.name) {
                let uid = try (captureActions ?? AskCaptureActions(database: database)).propose(action, arguments: args.mapValues { $0 as! String }, exchangeID: exchangeID, exchangeUID: exchangeUID)
                return try Self.json(["status": "proposed", "uid": uid, "note": "Shown to the owner to confirm; nothing changed. Do not say it is done."])
            }
            if let action = AskRecapAction(rawValue: call.name) {
                let registry = recapActions ?? AskRecapActions(database: database)
                let uid = try registry.propose(action, arguments: args.mapValues { $0 as! String }, exchangeID: exchangeID, exchangeUID: exchangeUID)
                if action.isImmediateOwnerAction { return try Self.json(["status":"done","uid":uid,"note":"Applied locally. Undo is available; no AI work was queued."]) }
                return try Self.json(["status": "proposed", "uid": uid, "note": "Shown to the owner to confirm; nothing changed or queued yet. Do not say it is done."])
            }
            if call.name == "create_reminder" || call.name == "create_event" {
                return try Self.json(["error": "This action requires the asynchronous tool path."])
            }
            if call.name == "save_file" {
                guard (args["content"] as! String).utf8.count <= 8 * 1024 * 1024 else { return try Self.json(["error": "File is too large"]) }
                guard let kind = AskStore.MadeKind(rawValue: args["kind"] as! String), ["text", "base64"].contains(args["encoding"] as! String) else { return try Self.json(["error": "Bad file kind or encoding"]) }
                let bytes: Data
                if args["encoding"] as! String == "base64" {
                    guard let decoded = Data(base64Encoded: args["content"] as! String) else { return try Self.json(["error": "Invalid base64"]) }; bytes = decoded
                } else { bytes = Data((args["content"] as! String).utf8) }
                guard kind == .file || String(data: bytes, encoding: .utf8) != nil else { return try Self.json(["error": "Rendered files require UTF-8 text"]) }
                let rewrite = AskCitations.rewrite(String(data: bytes, encoding: .utf8) ?? "", refs: state.fileRefs ?? state.refs)
                let filename = args["filename"] as! String, title = args["title"] as! String
                let format: String = [.document: "md", .sheet: "csv", .chart: "chart", .diagram: "mmd"][kind] ?? URL(fileURLWithPath: filename).pathExtension.lowercased()
                let uid = try AskLocalActions(database: database).proposeFile(.init(kind: kind.rawValue, title: title, spec: kind == .file ? "" : rewrite.text, format: format, filename: filename, bytes: kind == .file ? bytes : nil, sources: kind == .file ? [] : rewrite.sources), exchangeID: exchangeID, exchangeUID: exchangeUID, inputs: state.fileInputs)
                return try Self.json(["status": "proposed", "uid": uid, "note": "Review the confirmation card. No file created yet."])
            }
            if let action = AskLocalAction(rawValue: call.name) {
                let uid = try AskLocalActions(database: database, timeZone: timeZone).propose(action, arguments: args.mapValues { $0 as! String }, exchangeID: exchangeID, exchangeUID: exchangeUID)
                return try Self.json(["status": "proposed", "uid": uid, "note": "Review the confirmation card. Nothing changed yet."])
            }
            if ["read", "search"].contains(call.name) {
                try database.queue.write { try SpeakerStore(database: database).assignPendingClusters($0) }
            }
            if call.name == "sql" {
                // Audit 2 #19: coordinates are left out by SQLite itself (AskSQLSandbox). TRV1: hidden recordings
                // are readable there, marked by `conversation.ambient` and `hidden_reason`.
                let result = try AskSQLSandbox.read(path: database.queue.path, prepare: prepareSQL, seconds: sqlSeconds, interrupt: interrupt) { db in
                    try query(db, args["query"] as! String, state: &state)
                }
                return try paged(result, tool: call.name, arguments: signature, state: &state)
            }
            let result: [String: Any] = try database.queue.read { db in
                if let hostedEligibility {
                    return try hostedRead(db, call.name, args, eligibility: hostedEligibility, state: &state)
                }
                switch call.name {
                case "search": return try search(db, args, &state, semanticResults: semanticResults)
                case "list": return try list(db, args)
                case "read": return try read(db, args, &state)
                default: return ["error": "Unknown tool"]
                }
            }
            return try paged(result, tool: call.name, arguments: signature, state: &state)
        } catch let error as DatabaseError where call.name == "sql" {
            // ASK-1: the sandbox's progress handler stopped it (time budget or Cancel); SQLite alone says "interrupted".
            if error.resultCode == .SQLITE_INTERRUPT {
                return try Self.json(["error": "Query stopped: it ran longer than \(String(format: "%g", sqlSeconds)) seconds, too expensive to finish"])
            }
            // SQLite's own message, without SQL/arguments (which could contain transcript text).
            return try Self.json(["error": error.message ?? "SQLite error"])
        } catch AskSQLSandbox.Failure.unavailable {
            return try Self.json(["error": "sql is not available right now"])
        } catch let error as RecapTemplates.Invalid {
            return try Self.json(["error": error.message])
        } catch let error as AskRecapError {
            return try Self.json(["error": error.localizedDescription])
        } catch let error as AskActionError {
            return try Self.json(["error": error.localizedDescription.components(separatedBy: .newlines).first ?? "Could not create the item."])
        } catch { return try Self.json(["error": "Could not run tool; check the arguments and id"]) }
    }

    private func hostedRead(_ db: Database, _ tool: String, _ args: [String: Any],
                            eligibility: HostedConversationEligibility, state: inout State) throws -> [String: Any] {
        switch tool {
        case "read":
            guard args["what"] as? String == "conversation", let raw = args["id"] as? String, let id = Int64(raw) else {
                return ["error": "This kind of record isn’t available in Recap Cloud."]
            }
            if let start = try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [id]),
               start <= eligibility.joinedAt { return ["error": HostedConversationEligibility.beforeJoinNotice] }
            guard try eligibility.includes(db, conversation: id) else { return ["error": "Conversation not found"] }
            state.hostedConversations.insert(id)
            let parts = args["parts"] as? [String] ?? []
            var result: [String: Any] = ["conversation": ["id": id]]
            if parts.isEmpty || parts.contains("transcript") {
                result["lines"] = try transcript(db, conversation: id, state: &state)
            }
            if parts.isEmpty || parts.contains("summary"),
               let body = try hostedSummaryBody(db, conversation: id, eligibility: eligibility, state: &state) {
                result["summary"] = [["body": body]]
            }
            return result
        case "list":
            guard args["what"] as? String == "conversations" else {
                return ["error": "This kind of list isn’t available in Recap Cloud."]
            }
            // The ordinary list can include cached recaps, people and topic names with older provenance.
            let from = args["from"] as? String ?? "", to = args["to"] as? String ?? ""
            let rows = try Row.fetchAll(db, sql: """
                SELECT id,start_time,end_time,day FROM conversation c
                WHERE \(HostedConversationEligibility.eligibleConversationSQL) ORDER BY start_time DESC,id DESC
                """, arguments: ["joinedAt": eligibility.joinedAt])
            var result: [[String: Any]] = []
            for row in rows {
                let day: String = row["day"]
                guard (from.isEmpty || from <= day), (to.isEmpty || to >= day) else { continue }
                let id: Int64 = row["id"]
                state.hostedConversations.insert(id)
                var item: [String: Any] = ["id": id, "start": date(row["start_time"]), "end": date(row["end_time"]), "day": day]
                if let body = try hostedSummaryBody(db, conversation: id, eligibility: eligibility, state: &state),
                   let title = SearchTitle.summaryTitle(body: body) { item["title"] = title }
                result.append(item)
            }
            return ["conversations": result]
        case "search":
            let query = args["query"] as? String ?? "", kinds = args["kinds"] as? [String] ?? []
            let from = args["from"] as? String ?? "", to = args["to"] as? String ?? ""
            var hits: [[String: Any]] = []
            var transcripts: [Int64: [ProcessingStore.TranscriptLine]] = [:]
            for hit in try KeywordSearch(database: database).lines(db, matchingAny: [query], within: .everything, limit: nil) {
                let kind = hit.importUID == nil ? "transcript" : "import"
                guard kinds.isEmpty || kinds.contains(kind),
                      let id = hit.conversationID, try eligibility.includes(db, conversation: id),
                      try eligibility.safeSpan(db, start: hit.anchor.start, end: hit.anchor.end, segment: hit.anchor.segmentID) else { continue }
                let day = date(hit.anchor.start, format: "yyyy-MM-dd")
                guard (from.isEmpty || from <= day), (to.isEmpty || to >= day) else { continue }
                state.hostedConversations.insert(id)
                let anchor = AskStore.Anchor(segmentID: hit.anchor.segmentID, startTime: hit.anchor.start,
                                             endTime: hit.anchor.end, quote: hit.anchor.quote)
                var result: [String: Any] = ["kind": kind, "id": id, "conversation_id": id, "ref": state.reference(anchor), "snippet": anchor.quote]
                if let speaker = try hostedSpeaker(db, conversation: id, anchor: anchor, cache: &transcripts) {
                    result["speaker"] = speaker
                    result["snippet"] = "\(speaker): \(anchor.quote)"
                }
                hits.append(result)
            }
            if (kinds.isEmpty || kinds.contains("summary")), !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT c.id AS id,c.start_time AS start,c.day AS day,s.body AS body
                    FROM conversation c JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                    WHERE \(HostedConversationEligibility.eligibleConversationSQL) AND s.run_id IS NOT NULL
                      AND instr(lower(COALESCE(json_extract(s.body,'$.title'),'')),lower(:query))>0
                    ORDER BY c.start_time DESC,c.id DESC
                    """, arguments: ["joinedAt": eligibility.joinedAt, "query": query])
                for row in rows {
                    let id: Int64 = row["id"]
                    let day: String = row["day"]
                    guard (from.isEmpty || from <= day), (to.isEmpty || to >= day) else { continue }
                    guard let body = try hostedSummaryBody(db, conversation: id, eligibility: eligibility, state: &state),
                          let title = SearchTitle.summaryTitle(body: body) else { continue }
                    state.hostedConversations.insert(id)
                    hits.append(["kind": "summary", "id": id, "conversation_id": id, "title": title, "time": date(row["start"]), "ref": "", "snippet": title])
                }
            }
            return ["hits": hits]
        default: return ["error": "This tool isn’t available in Recap Cloud."]
        }
    }

    /// The owner's current speaker name for one eligible line, from the transcript's own current labels, never cached metadata.
    private func hostedSpeaker(_ db: Database, conversation: Int64, anchor: AskStore.Anchor,
                               cache: inout [Int64: [ProcessingStore.TranscriptLine]]) throws -> String? {
        let lines: [ProcessingStore.TranscriptLine]
        if let saved = cache[conversation] { lines = saved } else {
            lines = try ConversationTranscript.read(db, conversationID: conversation, store: ProcessingStore(database: database))?.lines ?? []
            cache[conversation] = lines
        }
        return lines.first { $0.segmentID == anchor.segmentID && $0.startTime == anchor.startTime && $0.endTime == anchor.endTime }?.speaker
            ?? lines.first { $0.segmentID == anchor.segmentID && $0.startTime <= anchor.startTime && $0.endTime >= anchor.endTime }?.speaker
    }
    /// A recap body or title may leave only when the run that wrote it still reads eligible inputs (the same check read uses).
    private func hostedSummaryBody(_ db: Database, conversation: Int64, eligibility: HostedConversationEligibility, state: inout State) throws -> String? {
        guard let cached = try Row.fetchOne(db, sql: "SELECT body,run_id FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversation)]),
              let run: Int64 = cached["run_id"],
              try eligibility.includes(db, ProcessingQueue.recordedInputs(db, run: run)) else { return nil }
        state.hostedSummaryRuns.insert(run)
        return cached["body"] as String
    }
    private func query(_ db: Database, _ query: String, state: inout State) throws -> [String: Any] {
        let statement = try db.makeStatement(sql: query)
        // EXPLAIN output names the sandbox's inner views.
        guard sqlite3_stmt_isexplain(statement.sqliteStatement) == 0 else { return ["error": "EXPLAIN is not available"] }
        // Let SQLite reject writes itself, including WITH ... DELETE.
        let cursor = try Row.fetchCursor(statement)
        var rows: [Row] = []
        var byteCount = 0
        while let row = try cursor.next() {
            guard rows.count < 2_000, row.databaseValues.count <= 100 else { throw AskQueryLimit.exceeded }
            byteCount += row.databaseValues.reduce(0) { count, value in
                switch value.storage {
                case .string(let text): return count + text.utf8.count
                case .blob(let data): return count + data.count
                default: return count + 16
                }
            }
            guard byteCount <= 2 * 1024 * 1024 else { throw AskQueryLimit.exceeded }
            rows.append(row.copy())
        }
        var columns = statement.columnNames
        var values = rows.map { PageValue(value: Array($0.databaseValues).map(Self.value)) }
        if query.localizedCaseInsensitiveContains("transcript") {
            columns.append("refs")
            for index in rows.indices {
                var refs: [String] = []
                for value in rows[index].databaseValues {
                    guard case .string(let text) = value.storage else { continue }
                    for anchor in try Row.fetchAll(db, sql: "SELECT segment_id,start_time,end_time,text FROM transcript_chunk WHERE text=? ORDER BY start_time,id", arguments: [text]) {
                        refs.append(state.reference(.init(segmentID: anchor["segment_id"], startTime: Int64(((anchor["start_time"] as Double) * 1000).rounded()), endTime: Int64(((anchor["end_time"] as Double) * 1000).rounded()), quote: anchor["text"])))
                    }
                }
                let cells = Array(rows[index].databaseValues).map(Self.value) + [refs]
                values[index] = PageValue(value: cells, refs: refs)
            }
        }
        return ["columns": columns, "rows": values]
    }
    private static func value(_ value: DatabaseValue) -> Any {
        switch value.storage {
        case .null: return NSNull()
        case .int64(let n): return n
        case .double(let n): return n
        case .string(let text): return text
        case .blob(let data): return "<blob \(data.count) bytes>"
        }
    }
    private func objects(_ db: Database, _ sql: String, _ args: StatementArguments = []) throws -> [[String: Any]] {
        try Row.fetchAll(db, sql: sql, arguments: args).map { row in Dictionary(uniqueKeysWithValues: zip(row.columnNames, row.databaseValues.map(Self.value))) }
    }
    private func date(_ ms: Int64, format: String = "yyyy-MM-dd HH:mm:ss") -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = format
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
    private func line(_ anchor: AskStore.Anchor, state: inout State) -> [String: Any] {
        let ref = state.reference(anchor)
        return ["ref": ref, "text": "[\(ref)] \(date(anchor.startTime)): \(anchor.quote)", "segment_id": anchor.segmentID, "time": date(anchor.startTime)]
    }
    private func transcript(_ db: Database, conversation: Int64, state: inout State) throws -> [[String: Any]] {
        guard let transcript = try ConversationTranscript.read(db, conversationID: conversation, store: ProcessingStore(database: database)) else { return [] }
        if let hostedEligibility {
            return try transcript.lines.compactMap { source in
                guard try hostedEligibility.safeSpan(db, start: source.startTime, end: source.endTime, segment: source.segmentID) else { return nil }
                var output = line(.init(segmentID: source.segmentID, startTime: source.startTime, endTime: source.endTime, quote: source.text), state: &state)
                if let speaker = source.speaker {
                    output["speaker"] = speaker
                    output["text"] = "[\(output["ref"] as! String)] \(date(source.startTime)): \(speaker): \(source.text)"
                }
                return output
            }
        }
        let place = try String.fetchOne(db, sql: "SELECT \(PlaceStore.displayNameSQL) FROM conversation c JOIN place p ON p.id=c.place_id WHERE c.id=?", arguments: [conversation])
        return transcript.lines.enumerated().map { index, source in
            var output = line(.init(segmentID: source.segmentID, startTime: source.startTime, endTime: source.endTime, quote: source.text), state: &state)
            output["line"] = index + 1
            output["start_time"] = source.startTime
            output["end_time"] = source.endTime
            output["end"] = date(source.endTime)
            output["gap_seconds"] = index == 0 ? 0 : Double(max(0, source.startTime - transcript.lines[index - 1].endTime)) / 1000
            output["place"] = place ?? "Unknown"
            if let speaker = source.speaker {
                output["speaker"] = speaker
                output["text"] = "[\(output["ref"] as! String)] \(date(source.startTime)): \(speaker): \(source.text)"
            }
            return output
        }
    }
    private func items(_ db: Database, condition: String, id: String, state: inout State) throws -> [[String: Any]] {
        // TRV1: items of hidden conversations are included, marked `hidden` so Ask can say so.
        // ASK-6: items of kept-private conversations, or quoting kept-private lines, are not.
        let kept = try AskKeptPrivate(db)
        let rows = try objects(db, "SELECT i.*,p.name AS who,t.title AS topic,COALESCE(NOT \(ConversationOperations.shownSQL),0) AS hidden FROM item i LEFT JOIN person p ON p.id=i.person_id LEFT JOIN thread t ON t.id=i.thread_id LEFT JOIN conversation c ON c.id=i.conversation_id WHERE (\(condition)) AND NOT \(RuleProcessingIntervals.privateConversationSQL) ORDER BY i.id", [id])
        var output: [[String: Any]] = []
        for var row in rows {
            if let conversation = row["conversation_id"] as? Int64, kept.conversationIDs.contains(conversation) { continue }
            let anchors = try Row.fetchAll(db, sql: "SELECT src.*,s.import_id AS lane FROM item_source src LEFT JOIN segment s ON s.id=src.segment_id WHERE src.item_id=? ORDER BY src.start_time,src.segment_id", arguments: [row["id"] as? Int64])
            if anchors.contains(where: { anchor in kept.covers(start: anchor["start_time"], end: anchor["end_time"], importID: anchor["lane"]) }) { continue }
            row["refs"] = anchors.map { state.reference(.init(segmentID: $0["segment_id"], startTime: $0["start_time"], endTime: $0["end_time"], quote: $0["quote"])) }
            // A kept-private topic is not named, even on an ordinary item filed under it.
            if let topic = row["thread_id"] as? Int64, kept.topicIDs.contains(topic) { row["thread_id"] = NSNull(); row["topic"] = NSNull() }
            output.append(row)
        }
        return output
    }
    /// PRF1: a person's or pet's current details, each with its fact_id (for update_person's profile operations),
    /// who wrote it, and refs to the sentences that say it. Sentences from conversations Ask cannot see (hidden or, ASK-6,
    /// kept private) are left out, and so is a learned detail that only they support.
    private func profile(_ db: Database, person: Int64, state: inout State) throws -> [[String: Any]] {
        let facts = try ProfileStore.facts(db, person: person)
        let ids = Array(Set(facts.flatMap { $0.sources.map(\.conversationID) })).sorted()
        // ASK-6: kept private as `AskKeptPrivate` has it, so a conversation retired into a kept-private one is too.
        let kept = try AskKeptPrivate(db).conversationIDs
        let shown = ids.isEmpty ? Set<Int64>() : Set(try Int64.fetchAll(db, sql: "SELECT c.id FROM conversation c WHERE \(ConversationOperations.shownSQL) AND c.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(ids))).subtracting(kept)
        var output: [[String: Any]] = []
        for fact in facts {
            let sources = fact.sources.filter { shown.contains($0.conversationID) }
            if fact.author == .learned && sources.isEmpty { continue }
            var refs: [String] = []
            for source in sources {
                guard let segment = source.segmentID, let start = source.start else { continue }
                refs.append(state.reference(.init(segmentID: segment, startTime: start, endTime: source.end ?? start, quote: source.sentence)))
            }
            output.append(["fact_id": fact.id, "field": fact.field, "value": fact.displayValue, "unit": fact.unit ?? "",
                           "author": fact.author == .owner ? "owner" : "learned", "observed_on": fact.observedOn ?? "",
                           "refs": refs, "conversation_ids": Array(Set(sources.map(\.conversationID))).sorted()])
        }
        return output
    }
    private func read(_ db: Database, _ args: [String: Any], _ state: inout State) throws -> [String: Any] {
        let what = args["what"] as! String, id = args["id"] as! String
        switch what {
        case "conversation":
            // TRV1: a hidden recording reads too, marked `hidden` (its `hidden_reason` says why). ASK-6: a kept-private one
            // doesn't, nor one retired into it. The row's own id is checked: SQLite matches "2.0" or " 2 " to row 2.
            guard let conversation = try objects(db, "SELECT *,NOT \(ConversationOperations.shownSQL) AS hidden FROM conversation c WHERE c.id=?", [id]).first,
                  let conversationID = conversation["id"] as? Int64, try !AskKeptPrivate(db).conversationIDs.contains(conversationID) else { return ["error": "Conversation not found"] }
            let evidence = try conversationInputs(db, row: conversation, start: "start_time", end: "end_time")
            let parts = args["parts"] as! [String]
            var output: [String: Any] = ["conversation": PageValue(value: conversation, inputs: evidence)]
            if parts.isEmpty || parts.contains("transcript") { output["lines"] = try transcript(db, conversation: conversationID, state: &state) }
            if parts.isEmpty || parts.contains("summary") {
                output["summary"] = try objects(db, "SELECT body FROM summary WHERE scope='conversation' AND scope_key=?", [String(conversationID)])
                    .map { PageValue(value: $0, inputs: evidence) }
            }
            if parts.isEmpty || parts.contains("items") { output["items"] = try items(db, condition: "i.conversation_id=?", id: id, state: &state) }
            return output
        case "person", "topic":
            let person = what == "person", table = person ? "person" : "thread", link = person ? "conversation_person" : "conversation_thread", column = person ? "person_id" : "thread_id"
            guard let entity = try objects(db, "SELECT * FROM \(table) WHERE id=?", [id]).first, let entityID = entity["id"] as? Int64 else { return ["error": "Not found"] }
            // ASK-6: a topic linked to a kept-private conversation is kept private, as for its cloud summary. The row's own
            // id is checked: SQLite matches "2.0" or " 2 " to row 2.
            if !person, try RuleProcessingIntervals.topicIsPrivate(db, id: entityID) { return ["error": "Not found"] }
            if person, let personID = Int64(id) {
                let details = try profile(db, person: personID, state: &state)
                return [what: PageValue(value: entity, inputs: [.person(personID)]), "profile": details,
                        "conversations": try conversations(db, whereSQL: "c.id IN (SELECT conversation_id FROM \(link) WHERE \(column)=? UNION SELECT conversation_id FROM item WHERE \(column)=?)", arguments: [id, id]), "items": try items(db, condition: "i.\(column)=?", id: id, state: &state)]
            }
            return [what: PageValue(value: entity, inputs: person ? [.person(entityID)] : [.topic(entityID)]),"conversations": try conversations(db, whereSQL: "c.id IN (SELECT conversation_id FROM \(link) WHERE \(column)=? UNION SELECT conversation_id FROM item WHERE \(column)=?)", arguments: [id, id]), "items": try items(db, condition: "i.\(column)=?", id: id, state: &state)]
        case "place":
            // R36: names and times only; coordinates never reach the model.
            return ["place": try objects(db, "SELECT p.id,\(PlaceStore.displayNameSQL) AS name,p.created_at FROM place p WHERE p.id=?", [id]), "conversations": try conversations(db, whereSQL: "c.place_id=?", arguments: [id]), "visits": try objects(db, "SELECT arrival,departure FROM place_visit WHERE place_id=? ORDER BY COALESCE(arrival,departure) DESC", [id])]
        case "day":
            // ASK-6: a day line built from a kept-private conversation is left out with it.
            var dayLine: [PageValue] = []
            if try !AskKeptPrivate(db).rollupKeys.contains(id) {
                let rows = try objects(db, "SELECT body FROM summary WHERE scope='day' AND scope_key=?", [id])
                let evidence = rows.isEmpty ? [] : try summaryInputs(db, scope: "day", key: id)
                dayLine = rows.map { PageValue(value: $0, inputs: evidence) }
            }
            return ["day_line": dayLine, "conversations": try conversations(db, whereSQL: "c.day=?", arguments: [id])]
        case "import":
            let kept = try AskKeptPrivate(db)
            if let cid = try Int64.fetchOne(db, sql: "SELECT c.id FROM conversation c JOIN outside_import i ON i.id=c.import_id WHERE i.uid=? AND c.state!='merged'", arguments: [id]) {
                // ASK-6: an import placed in a kept-private stretch is kept private.
                guard !kept.conversationIDs.contains(cid) else { return ["error": "Not found"] }
                return ["import": try objects(db, "SELECT * FROM outside_import WHERE uid=?", [id]), "lines": try transcript(db, conversation: cid, state: &state)]
            }
            let lines = try Row.fetchAll(db, sql: "SELECT t.*,s.import_id AS lane FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id JOIN outside_import i ON i.id=s.import_id WHERE i.uid=? ORDER BY t.start_time,t.id", arguments: [id]).filter { line in
                !kept.covers(start: Int64(((line["start_time"] as Double) * 1000).rounded()), end: Int64(((line["end_time"] as Double) * 1000).rounded()), importID: line["lane"])
            }
            return ["import": try objects(db, "SELECT * FROM outside_import WHERE uid=?", [id]), "lines": lines.map { line(.init(segmentID: $0["segment_id"], startTime: Int64((($0["start_time"] as Double) * 1000).rounded()), endTime: Int64((($0["end_time"] as Double) * 1000).rounded()), quote: $0["text"]), state: &state) }]
        case "file":
            guard let row = try Row.fetchOne(db, sql: "SELECT m.* FROM made_item m WHERE m.uid=? AND m.retained_until IS NULL AND \(AskStore.madeAvailableDuringForget)", arguments: [id]),
                  try !fileIsPrivate(db, id: row["id"], kept: try AskKeptPrivate(db)) else { return ["error": "File not found"] }
            let evidence = try AskContextInput.madeFileInputs(db, madeItemID: row["id"])
            let bytes: Data? = row["content"]
            let content = bytes.flatMap { $0.contains(0) ? nil : String(data: $0, encoding: .utf8) }
                ?? (bytes.map { "<binary \($0.count) bytes; \(row["format"] as String)>" } ?? (row["spec"] as String))
            return ["uid": id, "title": PageValue(value: row["title"] as String, inputs: evidence),
                    "kind": row["kind"] as String, "format": row["format"] as String, "content": PageValue(value: content, inputs: evidence)]
        default: return ["error": "Unknown read kind"]
        }
    }
    private func conversations(_ db: Database, whereSQL: String = "1", arguments: StatementArguments = []) throws -> [[String: Any]] {
        var rows = try objects(db, """
            SELECT c.id,c.start_time AS start,c.end_time AS end,c.day,c.import_id,
              COALESCE(json_extract(s.body,'$.title'),'') AS title,COALESCE(json_extract(s.body,'$.gist'),'') AS gist,\(PlaceStore.displayNameSQL) AS place,
              NOT \(ConversationOperations.shownSQL) AS hidden,c.hidden_reason
            FROM conversation c LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            LEFT JOIN place p ON p.id=c.place_id WHERE c.state!='merged' AND NOT \(RuleProcessingIntervals.privateConversationSQL) AND (\(whereSQL))
            ORDER BY c.start_time DESC,c.id DESC
            """, arguments)
        // ASK-6: a kept-private topic is not named, even on an ordinary conversation linked to it.
        let keptTopics = try rows.isEmpty ? Set<Int64>() : AskKeptPrivate(db).topicIDs
        for index in rows.indices {
            let id = rows[index]["id"] as! Int64
            rows[index][Self.pageInputs] = try conversationInputs(db, row: rows[index], start: "start", end: "end")
            rows[index]["people"] = try objects(db, "SELECT p.id,p.name FROM person p JOIN conversation_person l ON l.person_id=p.id WHERE l.conversation_id=?", [id])
            rows[index]["topics"] = try objects(db, "SELECT t.id,t.title FROM thread t JOIN conversation_thread l ON l.thread_id=t.id WHERE l.conversation_id=?", [id])
                .filter { !keptTopics.contains($0["id"] as? Int64 ?? -1) }
            rows[index]["line_count"] = try ConversationTranscript.read(db, conversationID: id, store: ProcessingStore(database: database))?.lines.count ?? 0
            rows[index]["start"] = date(rows[index]["start"] as! Int64); rows[index]["end"] = date(rows[index]["end"] as! Int64)
        }
        return rows
    }
    private func list(_ db: Database, _ args: [String: Any]) throws -> [String: Any] {
        let what = args["what"] as! String, q = args["query"] as! String
        var rows: [[String: Any]]
        // ASK-6: kept-private conversations are not listed or counted, and neither are topics linked to them or day
        // lines built from them.
        let kept = try AskKeptPrivate(db), privateSQL = RuleProcessingIntervals.privateConversationSQL
        switch what {
        case "conversations":
            var conditions: [String] = [], values: [String] = []
            for (filter, condition) in [("from", "c.day>=?"), ("to", "c.day<=?"), ("person_id", "c.id IN (SELECT conversation_id FROM conversation_person WHERE person_id=?)"), ("topic_id", "c.id IN (SELECT conversation_id FROM conversation_thread WHERE thread_id=?)"), ("collection_id", "c.id IN (SELECT conversation_id FROM (\(CollectionsStore.membershipSQL)) WHERE collection_id=?)"), ("place_id", "c.place_id=?")] {
                if let value = args[filter] as? String, !value.isEmpty { conditions.append(condition); values.append(value) }
            }
            rows = try conversations(db, whereSQL: conditions.isEmpty ? "1" : conditions.joined(separator: " AND "), arguments: StatementArguments(values))
        case "people": rows = try objects(db, "SELECT p.id,p.name,COUNT(c.id) AS conversations,MIN(c.start_time) AS first_seen,MAX(c.end_time) AS last_seen FROM person p LEFT JOIN conversation_person l ON l.person_id=p.id LEFT JOIN conversation c ON c.id=l.conversation_id AND \(ConversationOperations.shownSQL) AND NOT \(privateSQL) GROUP BY p.id ORDER BY last_seen DESC,p.id DESC")
        case "topics":
            rows = try objects(db, "SELECT t.id,t.title,COUNT(c.id) AS conversations,MAX(c.end_time) AS last_seen FROM thread t LEFT JOIN conversation_thread l ON l.thread_id=t.id LEFT JOIN conversation c ON c.id=l.conversation_id AND \(ConversationOperations.shownSQL) GROUP BY t.id ORDER BY last_seen DESC,t.id DESC")
                .filter { row in !kept.topicIDs.contains(row["id"] as? Int64 ?? -1) }
        case "collections": rows = try objects(db, "SELECT f.id,f.uid,f.name,f.created_at,COUNT(c.id) AS conversations FROM collection f LEFT JOIN (\(CollectionsStore.membershipSQL)) i ON i.collection_id=f.id LEFT JOIN conversation c ON c.id=i.conversation_id AND c.state!='merged' AND \(ConversationOperations.shownSQL) AND NOT \(privateSQL) GROUP BY f.id ORDER BY f.created_at DESC,f.id DESC")
        case "places": rows = try objects(db, "SELECT p.id,\(PlaceStore.displayNameSQL) AS label,COUNT(c.id) AS visits FROM place p LEFT JOIN conversation c ON c.place_id=p.id AND NOT \(privateSQL) GROUP BY p.id ORDER BY MAX(c.end_time) DESC,p.id DESC")
        case "days":
            rows = try objects(db, "SELECT day AS date,COUNT(*) AS conversations,SUM(end_time-start_time)/60000.0 AS minutes,EXISTS(SELECT 1 FROM summary s WHERE s.scope='day' AND s.scope_key=c.day) AS has_day_line FROM conversation c WHERE state!='merged' AND \(ConversationOperations.shownSQL) AND NOT \(privateSQL) GROUP BY day ORDER BY day DESC")
            for i in rows.indices where kept.rollupKeys.contains(rows[i]["date"] as? String ?? "") { rows[i]["has_day_line"] = Int64(0) }
        case "imports": rows = try objects(db, "SELECT i.uid,COALESCE((SELECT json_extract(su.body,'$.title') FROM summary su JOIN conversation c ON su.scope='conversation' AND su.scope_key=CAST(c.id AS TEXT) WHERE c.import_id=i.id),'') AS title,i.kind,i.created_at AS imported_at,i.time_known,(SELECT COUNT(*) FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE s.import_id=i.id) AS line_count FROM outside_import i WHERE NOT EXISTS(SELECT 1 FROM conversation c WHERE c.import_id=i.id AND \(privateSQL)) ORDER BY i.created_at DESC,i.id DESC")
        case "files":
            rows = try Row.fetchAll(db, sql: "SELECT m.id,m.uid,m.title,m.kind,m.format,m.created_at,m.exchange_id FROM made_item m WHERE m.retained_until IS NULL AND \(AskStore.madeAvailableDuringForget) ORDER BY m.created_at DESC,m.id DESC")
                .filter { row in try !fileIsPrivate(db, id: row["id"], kept: kept) }
                .map { row in Dictionary(uniqueKeysWithValues: zip(row.columnNames, row.databaseValues.map(Self.value))) }
        default: return ["error": "Unknown list kind"]
        }
        rows = rows.filter { row in
            let text = (row["title"] as? String ?? row["name"] as? String ?? row["label"] as? String ?? row["date"] as? String ?? "") + " " + (row["gist"] as? String ?? "")
            return q.isEmpty || text.localizedCaseInsensitiveContains(q)
        }
        for i in rows.indices {
            for field in ["first_seen", "last_seen", "imported_at", "created_at"] {
                if let time = rows[i][field] as? Int64 { rows[i][field] = date(time) }
            }
        }
        if what != "conversations" {
            rows = rows.filter { row in
                let day = String((row["date"] as? String ?? row["created_at"] as? String ?? row["imported_at"] as? String ?? row["last_seen"] as? String ?? "").prefix(10))
                let from = args["from"] as! String, to = args["to"] as! String
                return (from.isEmpty || day >= from) && (to.isEmpty || day <= to)
            }
        }
        for index in rows.indices {
            if what == "people", let id = rows[index]["id"] as? Int64 {
                rows[index][Self.pageInputs] = [AskContextInput.person(id)]
            } else if what == "topics", let id = rows[index]["id"] as? Int64 {
                rows[index][Self.pageInputs] = [AskContextInput.topic(id)]
            } else if what == "files", let id = rows[index].removeValue(forKey: "id") as? Int64 {
                rows[index][Self.pageInputs] = try AskContextInput.madeFileInputs(db, madeItemID: id)
            }
        }
        return [what: rows]
    }
    private func search(_ db: Database, _ args: [String: Any], _ state: inout State,
                        semanticResults: AskSemanticSearch.Results?) throws -> [String: Any] {
        let query = args["query"] as! String, kinds = args["kinds"] as! [String]
        var hits: [[String: Any]] = []
        var semanticRefs: Set<String> = []
        // ASK-6: nothing from a kept-private conversation or stretch is a hit.
        let kept = try AskKeptPrivate(db)
        if let semanticResults, let semanticSearch,
           let matches = try? semanticSearch.matches(db, store: ProcessingStore(database: database), results: semanticResults) {
            for match in matches where !kept.conversationIDs.contains(match.conversationID) {
                if try kept.covers(db, segment: match.anchor.segmentID, start: match.anchor.startTime, end: match.anchor.endTime) { continue }
                let ref = state.reference(match.anchor)
                guard semanticRefs.insert(ref).inserted else { continue }
                var hit: [String: Any] = ["kind": match.importUID == nil ? "transcript" : "import",
                    "id": match.importUID as Any? ?? match.anchor.segmentID, "conversation_id": match.conversationID,
                    "time": date(match.anchor.startTime), "ref": ref, "snippet": match.text]
                if let speaker = match.speaker { hit["speaker"] = speaker }
                hits.append(hit)
            }
        }
        // TRV1: hidden recordings are searched too; their hits are marked `hidden` so Ask can say so.
        let hidden = Set(try Int64.fetchAll(db, sql: "SELECT id FROM conversation c WHERE NOT \(ConversationOperations.shownSQL)").map(String.init))
        if kinds.isEmpty || kinds.contains("transcript") || kinds.contains("import") {
            for hit in try KeywordSearch(database: database).lines(db, matchingAny: [query], within: .everything, limit: nil) {
                let kind = hit.importUID == nil ? "transcript" : "import"
                if !kinds.isEmpty && !kinds.contains(kind) { continue }
                if try kept.covers(db, segment: hit.anchor.segmentID, start: hit.anchor.start, end: hit.anchor.end) || (hit.conversationID.map { kept.conversationIDs.contains($0) } ?? false) { continue }
                let day = date(hit.anchor.start, format: "yyyy-MM-dd"), from = args["from"] as! String, to = args["to"] as! String
                if (!from.isEmpty && day < from) || (!to.isEmpty && day > to) { continue }
                let anchor = AskStore.Anchor(segmentID: hit.anchor.segmentID, startTime: hit.anchor.start, endTime: hit.anchor.end, quote: hit.anchor.quote)
                let ref = state.reference(anchor)
                guard !semanticRefs.contains(ref) else { continue }
                hits.append(["kind": kind, "id": hit.importUID as Any? ?? hit.anchor.segmentID, "conversation_id": hit.conversationID as Any? ?? NSNull(), "time": date(anchor.startTime), "ref": ref, "snippet": anchor.quote])
            }
        }
        // Voice labels are metadata, not words in the transcript's FTS index.
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           kinds.isEmpty || kinds.contains("transcript") || kinds.contains("import") {
            let voices = SpeakerStore(database: database)
            func matchesSpeaker(_ label: String) -> Bool {
                query.lowercased().hasPrefix("voice ")
                    ? label.caseInsensitiveCompare(query) == .orderedSame
                    : label.localizedCaseInsensitiveContains(query)
            }
            for cid in try Int64.fetchAll(db, sql: "SELECT id FROM conversation c WHERE state!='merged' AND NOT \(RuleProcessingIntervals.privateConversationSQL)") {
                guard try voices.speakers(db, turns: voices.turns(db, conversationID: cid)).contains(where: { $0.nonPersonReason == nil && matchesSpeaker($0.displayLabel) }) else { continue }
                guard let context = try ConversationTranscript.read(db, conversationID: cid, store: ProcessingStore(database: database)) else { continue }
                let kind = context.importID == nil ? "transcript" : "import"
                if !kinds.isEmpty && !kinds.contains(kind) { continue }
                for source in context.lines {
                    guard let speaker = source.speaker, matchesSpeaker(speaker), !kept.covers(start: source.startTime, end: source.endTime, importID: context.importID) else { continue }
                    let day = date(source.startTime, format: "yyyy-MM-dd"), from = args["from"] as! String, to = args["to"] as! String
                    if (!from.isEmpty && day < from) || (!to.isEmpty && day > to) { continue }
                    let anchor = AskStore.Anchor(segmentID: source.segmentID, startTime: source.startTime, endTime: source.endTime, quote: source.text)
                    let ref = state.reference(anchor)
                    if hits.contains(where: { $0["ref"] as? String == ref }) { continue }
                    hits.append(["kind": kind, "id": cid, "conversation_id": cid, "time": date(source.startTime),
                                 "ref": ref, "speaker": speaker, "snippet": "\(speaker): \(source.text)"])
                }
            }
        }
        for (kind, table, field, id) in [("summary", "summary", "body", "id"), ("item", "item", "text", "id"), ("person", "person", "name", "id"), ("topic", "thread", "title", "id"), ("place", "place", "COALESCE(NULLIF(trim(name),''),map_name)", "id"), ("file", "made_item m", "m.title || ' ' || m.spec", "uid")] where kinds.isEmpty || kinds.contains(kind) {
            for row in try Row.fetchAll(db, sql: "SELECT *,\(field) AS matched FROM \(table) WHERE \(kind == "file" ? "m.retained_until IS NULL AND \(AskStore.madeAvailableDuringForget) AND " : "")instr(lower(\(field)),lower(?))>0 ORDER BY \(id) DESC", arguments: [query]) {
                if try keptPrivate(db, kind: kind, row: row, kept: kept) { continue }
                var result: [String: Any] = ["kind": kind, "id": Self.value(row[id]), "snippet": row["matched"] as String, "conversation_id": NSNull(), "time": "", "ref": ""]
                if kind == "item" { result["conversation_id"] = Self.value(row["conversation_id"]) }
                if kind == "summary", row["scope"] as String == "conversation" { result["conversation_id"] = row["scope_key"] as String }
                if let cid = result["conversation_id"], !(cid is NSNull), let start = try Int64.fetchOne(db, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [String(describing: cid)]) { result["time"] = date(start) }
                if kind == "file" { result["time"] = date(row["created_at"]) }
                let day = String((result["time"] as! String).prefix(10)), from = args["from"] as! String, to = args["to"] as! String
                if (!from.isEmpty || !to.isEmpty) && (day.isEmpty || (!from.isEmpty && day < from) || (!to.isEmpty && day > to)) { continue }
                if kind == "summary" {
                    let scope: String = row["scope"], key: String = row["scope_key"]
                    result[Self.pageInputs] = try summaryInputs(db, scope: scope, key: key)
                } else if kind == "item", let cid: Int64 = row["conversation_id"] {
                    if let span = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [cid]) {
                        result[Self.pageInputs] = try AskContextInput.conversation(db, start: span["start_time"], end: span["end_time"], importID: span["import_id"])
                    }
                } else if kind == "person", let person: Int64 = row["id"] {
                    result[Self.pageInputs] = [AskContextInput.person(person)]
                } else if kind == "topic", let topic: Int64 = row["id"] {
                    result[Self.pageInputs] = [AskContextInput.topic(topic)]
                } else if kind == "file", let itemID: Int64 = row["id"] {
                    result[Self.pageInputs] = try AskContextInput.madeFileInputs(db, madeItemID: itemID)
                }
                hits.append(result)
            }
        }
        var result: [String: Any] = ["hits": hits.map { hit -> [String: Any] in
            var hit = hit
            if let cid = hit["conversation_id"], !(cid is NSNull), hidden.contains(String(describing: cid)) { hit["hidden"] = true }
            return hit
        }]
        if semanticResults?.partial == true { result["coverage"] = ["semantic": "partial"] }
        return result
    }
    /// ASK-6: a search row that is kept-private material: a recap or item of a kept-private conversation, an item quoting a
    /// kept-private stretch, a day or week line built from one, or a topic linked to one.
    private func keptPrivate(_ db: Database, kind: String, row: Row, kept: AskKeptPrivate) throws -> Bool {
        switch kind {
        case "summary":
            let scope: String = row["scope"], key: String = row["scope_key"]
            if scope == "conversation" { return Int64(key).map { kept.conversationIDs.contains($0) } ?? false }
            return kept.rollupKeys.contains(key)
        case "item":
            if let conversation: Int64 = row["conversation_id"], kept.conversationIDs.contains(conversation) { return true }
            return try Row.fetchAll(db, sql: "SELECT src.start_time,src.end_time,s.import_id AS lane FROM item_source src LEFT JOIN segment s ON s.id=src.segment_id WHERE src.item_id=?", arguments: [row["id"] as Int64])
                .contains { source in kept.covers(start: source["start_time"], end: source["end_time"], importID: source["lane"]) }
        case "topic": return kept.topicIDs.contains(row["id"] as Int64)
        case "file": return try fileIsPrivate(db, id: row["id"], kept: kept)
        default: return false
        }
    }
    private func conversationInputs(_ db: Database, row: [String: Any], start: String, end: String) throws -> [AskContextInput] {
        guard let lo = row[start] as? Int64, let hi = row[end] as? Int64 else { return [] }
        return try AskContextInput.conversation(db, start: lo, end: hi, importID: row["import_id"] as? Int64)
    }

    private func summaryInputs(_ db: Database, scope: String, key: String) throws -> [AskContextInput] {
        switch scope {
        case "conversation":
            guard let id = Int64(key), let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [id]) else { return [] }
            return try AskContextInput.conversation(db, start: row["start_time"], end: row["end_time"], importID: row["import_id"])
        case "day", "week":
            let inputs = try Row.fetchAll(db, sql: """
                SELECT i.segment_id,i.start_time,i.end_time
                FROM summary s JOIN run r ON r.id=s.run_id JOIN job_input i ON i.job_id=r.job_id
                WHERE s.scope=? AND s.scope_key=? AND i.start_time IS NOT NULL
                """, arguments: [scope, key])
            if !inputs.isEmpty {
                return inputs.map { .span(start: $0["start_time"], end: $0["end_time"], segment: $0["segment_id"]) }
            }
            // Device and older rollups may have no job ledger. The existing day
            // keys still identify the conversation spans their rollup represents.
            guard let days = RollupScopes.days(of: key, timeZone: timeZone), let first = days.first, let last = days.last else { return [] }
            return try Row.fetchAll(db, sql: """
                SELECT start_time,end_time,import_id FROM conversation WHERE day BETWEEN ? AND ? AND state!='merged'
                """, arguments: [first, last]).flatMap { row in
                try AskContextInput.conversation(db, start: row["start_time"], end: row["end_time"], importID: row["import_id"])
            }
        default: return []
        }
    }
    /// ASK-6: a made file (`made_item`) that cites a kept-private line is kept private with it.
    private func fileIsPrivate(_ db: Database, id: Int64, kept: AskKeptPrivate) throws -> Bool {
        guard !kept.intervals.isEmpty else { return false }
        return try Row.fetchAll(db, sql: "SELECT src.start_time,src.end_time,s.import_id AS lane FROM made_item_source src LEFT JOIN segment s ON s.id=src.segment_id WHERE src.made_item_id=?", arguments: [id])
            .contains { source in kept.covers(start: source["start_time"], end: source["end_time"], importID: source["lane"]) }
    }
    private func pageValue(_ raw: Any) -> PageValue {
        if let value = raw as? PageValue { return value }
        guard var row = raw as? [String: Any] else { return PageValue(value: raw) }
        let inputs = row.removeValue(forKey: Self.pageInputs) as? [AskContextInput] ?? []
        var refs = row["refs"] as? [String] ?? []
        if let ref = row["ref"] as? String, !ref.isEmpty { refs.append(ref) }
        return PageValue(value: row, inputs: inputs, refs: refs)
    }

    private func paged(_ result: [String: Any], tool: String, arguments: String, state: inout State) throws -> String {
        var pages: [(body: [String: Any], inputs: [AskContextInput], refs: [String])] = []
        var current: [String: Any] = [:], inputs: [AskContextInput] = [], refs: [String] = [], size = 0
        func appendEvidence(_ value: PageValue) {
            inputs.append(contentsOf: value.inputs)
            refs.append(contentsOf: value.refs)
        }
        func flush() {
            guard !current.isEmpty else { return }
            pages.append((current, inputs, refs))
            current = [:]; inputs = []; refs = []; size = 0
        }
        for key in result.keys.sorted() {
            let value = pageValue(result[key]!)
            if let array = value.value as? [Any], key != "columns" {
                if array.isEmpty { current[key] = array }
                for raw in array {
                    let element = pageValue(raw)
                    let count = (try Self.json(["v": element.value])).count
                    if size > 0 && size + count > Self.pageCharacters { flush() }
                    var entries = current[key] as? [Any] ?? []
                    entries.append(element.value); current[key] = entries; size += count
                    appendEvidence(element)
                }
            } else if let text = value.value as? String, text.count > Self.pageCharacters {
                var start = text.startIndex
                while start < text.endIndex {
                    let end = text.index(start, offsetBy: Self.pageCharacters, limitedBy: text.endIndex) ?? text.endIndex
                    if size > 0 { flush() }
                    current[key] = String(text[start..<end]); size = Self.pageCharacters
                    appendEvidence(value); flush(); start = end
                }
            } else {
                current[key] = value.value; size += (try Self.json([key: value.value])).count
                appendEvidence(value)
            }
        }
        flush()
        if pages.isEmpty { return "{}" }
        let tokens = pages.map { _ in UUID().uuidString }
        for i in pages.indices {
            var body = pages[i].body
            if let columns = result["columns"] { body["columns"] = columns }
            if i + 1 < pages.count { body["next_page"] = tokens[i + 1] }
            state.pages[tokens[i]] = Page(tool: tool, arguments: arguments, output: try Self.json(body),
                                          inputs: pages[i].inputs, refs: pages[i].refs)
        }
        // Recap Cloud has its own eligibility and provenance checks. Its existing reference set is unchanged.
        if hostedEligibility != nil { state.refs = state.referenceCatalog }
        let first = state.pages[tokens[0]]!
        return state.deliver(first)
    }
    static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self)
    }
}
