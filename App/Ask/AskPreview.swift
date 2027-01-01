#if DEBUG
import Foundation
import SwiftUI
import GRDB
import Security

/// Explicit simulator fixtures: no owner database, key, provider or capture is used.
enum AskPreview {
    static var scenario: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-F5AskScenario"), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }
    /// Native MRG1 screenshot runs select appearance without mutating simulator-wide settings.
    /// `-RecapAppearance light|dark` does the same for any run (the Xcode Cloud screen tour).
    static var mergeCaptureColorScheme: ColorScheme? {
        let args = ProcessInfo.processInfo.arguments
        let flag = scenario == "mrg1" ? "-MRG1Appearance" : "-RecapAppearance"
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        switch args[index + 1] {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
    /// Native MRG1 capture opens the shared merge sheet directly (launch argument, never stored).
    static var showsMergeCaptureSheet: Bool { scenario == "mrg1" && ProcessInfo.processInfo.arguments.contains("-MRG1MergeSheet") }
    @MainActor static func makeIfRequested() -> AskCoordinator? {
        guard let scenario else { return nil }
        if scenario == "perf1" { return PerformanceLibrary.shared.coordinator() }
        do {
            let db = try RecapDatabase(path: ":memory:"), store = AskStore(database: db)
            try db.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO segment(id,uid,start_time) VALUES(1,'f5-preview-segment',1793718900);
                    INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1793719078,1793719083,'Dan: Seal in spring.','fixture');
                    INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1793718900000,1793719200000,'2026-11-03','closed');
                    INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',1,'apple_fm','fixture',1,1,'device',1);
                    INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{"title":"Deck: planning and costs","gist":"Cedar, stairs and footings."}',1,1);
                    INSERT INTO person(id,name) VALUES(2,'Dan'); INSERT INTO thread(id,title) VALUES(2,'Deck');
                    INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,2,1); INSERT INTO conversation_thread VALUES(1,2,1);
                    """)
                if scenario == "pt1a" { try PeopleSample.seed(db) }
                if scenario == "prf1" { try PeopleSample.seed(db); try PeopleSample.seedProfiles(db) }
                if scenario == "mrg1" { try PeopleSample.seedMerge(db) }
                if scenario == "fn1" {
                    try PeopleSample.seed(db); try PeopleSample.seedFootnote(db)
                    // Footnote voices tour: the arrival toast through the app's own notification, posted every 8 s (it
                    // lasts 7 s) so the tour finds it whenever People opens. Its Undo is never tapped there.
                    Task { @MainActor in
                        for _ in 0..<15 {
                            NotificationCenter.default.post(name: FootnotePeople.addedNotification, object: nil,
                                                            userInfo: ["added": [FootnotePeople.Added(personID: PeopleSample.footnotePersonID, name: "Sam")]])
                            try? await Task.sleep(for: .seconds(8))
                        }
                    }
                }
                if scenario == "orgb" { try ORGBSample.seed(db) }
                if scenario == "demo" { try DemoLibrary.seed(db) }
                // DEMO1: the demo library's Ask starts with no earlier questions about the deck fixture.
                for question in scenario == "demo" ? [] : ["Summarize the deck plan", "What is still open?"] {
                    let ids = try store.beginExchange(db, threadID: nil, question: question, scope: .everything, scopeLabel: "")
                    try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "Saved conversation.", sources: [], engine: "cloud")
                }
                if scenario == "files" {
                    let ids = try store.beginExchange(db, threadID: nil, question: "Make notes", scope: .everything, scopeLabel: "")
                    for (index, title) in ["Deck plan", "Garden notes"].enumerated() {
                        let uid = try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .file, title: title, spec: "", specVersion: 2,
                            sources: [.init(segmentID: 1, startTime: 1793719078000, endTime: 1793719083000, quote: "Seal in spring.")],
                            format: "txt", filename: "notes.txt", content: Data("Seal in spring.".utf8))
                        let date = Calendar.current.date(byAdding: .day, value: -index, to: Date())!
                        try db.execute(sql: "UPDATE made_item SET created_at=? WHERE uid=?", arguments: [Int64(date.timeIntervalSince1970 * 1000), uid])
                    }
                }
            }
            let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("F5Preview-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let choices = AskModelSettings(defaults: try! AccountSettings(database: RecapDatabase(path: ":memory:")), keys: Keys())
            let hosted: HostedAskRoute?
            if scenario == "hostedlimit" { hosted = try PreviewHosted.route() } else { hosted = nil }
            let service = AskService(database: db, asks: store, http: PreviewHTTP(hold: scenario != "answered" && scenario != "streaming" && scenario != "hostedlimit", actions: scenario == "actions", streaming: scenario == "streaming" || scenario == "streaming-held",
                                                                         demoAnswer: scenario == "demo" ? DemoLibrary.askAnswer : nil, hostedPaused: scenario == "hostedlimit"), keys: Keys(), provider: .openrouter, hosted: hosted)
            // PPH1: faces read the fixture's photos, not the simulator's own library.
            PersonPhotoLibrary.shared.attach(db)
            return AskCoordinator(database: db, service: service, choices: choices,
                madeFiles: MadeFiles(root: root, database: db, renderers: .live()), playback: Playback(), phoneActions: PhoneActions())
        } catch { return AskCoordinator(database: nil, service: nil, choices: AskModelSettings(defaults: try! AccountSettings(database: RecapDatabase(path: ":memory:")), keys: Keys())) }
    }
    @MainActor static func startIfRequested(_ model: AskCoordinator) async {
        guard let scenario else { return }
        if scenario == "files" || scenario == "pt1a" || scenario == "prf1" || scenario == "fn1" || scenario == "mrg1" || scenario == "orgb" || scenario == "perf1" { return }
        if scenario == "demo" {
            guard DemoLibrary.opensAsk else { return }
            model.open(scope: .everything, hint: "")
            model.submit(DemoLibrary.askQuestion)
            return
        }
        model.open(scope: .conversation(start: 1793718900000, end: 1793719200000), hint: "Deck planning")
        if scenario != "empty" {
            model.submit("Make a deck plan.")
            if scenario == "cancelled" {
                try? await Task.sleep(for: .seconds(8)); model.cancel()
            }
        }
    }
    @MainActor final class PhoneActions: PhoneActionStore {
        func requestReminders() async throws -> Bool { true }
        func requestEvents() async throws -> Bool { true }
        func addReminder(title: String, due: Date?, listID: String?) throws -> String { "preview-reminder" }
        func addEvent(title: String, start: Date, end: Date) throws -> String { "preview-event" }
        func deleteReminder(identifier: String) throws {}
        func deleteEvent(identifier: String) throws {}
    }
    struct Keys: ProviderKeyStoring {
        func read(for provider: ProcessingProvider) throws -> String? { "fixture-placeholder" }
        func contains(_ provider: ProcessingProvider) throws -> Bool { true }
        func save(_ key: String, for provider: ProcessingProvider) throws {}
        func delete(for provider: ProcessingProvider) throws {}
    }
    @MainActor final class Playback: DayMomentPlayback {
        func stop() {}
        func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?) async throws { _ = await gate?() }
    }
    /// A synthetic hosted membership for the Ask limit notice screenshot. Nothing leaves the simulator.
    enum PreviewHosted {
        static func route() throws -> HostedAskRoute? {
            guard let configuration = HostedCloudConfiguration(info: [
                "RecapHostedURL": "https://cloud.example.com",
                "RecapHostedProcessingDisclosure": "Synthetic disclosure for this preview.",
                "RecapSignInWithApple": true
            ]) else { return nil }
            let items = PreviewSecItems()
            let store = HostedCloudMembershipStore(items: items)
            try store.save(HostedCloudMembership(origin: configuration.origin,
                session: AccountSession(token: "preview-token", accountID: "preview-account", appleUser: "preview-user", created: true),
                joinedAt: 0, active: true))
            return HostedAskRoute(configuration: configuration, membershipStore: store)
        }
    }
    final class PreviewSecItems: ArchiveSecItemAccess, @unchecked Sendable {
        private var data: Data?
        func add(_ attributes: [String: Any]) -> OSStatus {
            guard data == nil else { return errSecDuplicateItem }
            data = attributes[kSecValueData as String] as? Data
            return data == nil ? errSecParam : errSecSuccess
        }
        func copyMatching(_ query: [String: Any], result: inout CFTypeRef?) -> OSStatus {
            guard let data else { return errSecItemNotFound }
            result = data as CFData
            return errSecSuccess
        }
        func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
            guard data != nil else { return errSecItemNotFound }
            data = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }
        func delete(_ query: [String: Any]) -> OSStatus {
            guard data != nil else { return errSecItemNotFound }
            data = nil
            return errSecSuccess
        }
    }
    actor PreviewHTTP: AskHTTP {
        let hold: Bool
        let actions: Bool
        let streaming: Bool
        /// DEMO1: read the demo's written recap, then answer with this.
        let demoAnswer: String?
        let hostedPaused: Bool
        var round = 0
        init(hold: Bool, actions: Bool = false, streaming: Bool = false, demoAnswer: String? = nil, hostedPaused: Bool = false) {
            self.hold = hold; self.actions = actions; self.streaming = streaming; self.demoAnswer = demoAnswer; self.hostedPaused = hostedPaused
        }
        func stream(_ request: URLRequest, receive: (HTTPURLResponse, Data) async throws -> Void) async throws -> HTTPURLResponse {
            guard streaming else {
                let (data, response) = try await send(request); try await receive(response, data); return response
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            func event(_ object: [String: Any]) throws -> Data {
                var bytes = Data("data: ".utf8); bytes.append(try JSONSerialization.data(withJSONObject: object)); bytes.append(contentsOf: "\n\n".utf8); return bytes
            }
            // The same synthetic Ask entry point, now exercising the production SSE path.
            try await Task.sleep(for: .seconds(3))
            let answer = "# Deck plan\n\nCedar boards are ready for the next step. Review the stairs and footings before ordering supplies.\n\n- Order the cedar boards\n- Confirm the five-foot stairs\n- Seal the deck in spring\n\n> Keep the plan simple and review each cost before you order."
            let words = answer.split(separator: " ", omittingEmptySubsequences: false)
            for (index, word) in words.enumerated() {
                try Task.checkCancellation()
                try await receive(response, event(["type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": (index == 0 ? "" : " ") + word]))
                try await Task.sleep(for: .milliseconds(hold ? 700 : 140))
            }
            if hold { try await Task.sleep(for: .seconds(3600)) }
            try await receive(response, event(["type": "response.completed", "response": ["id": "fixture-stream", "status": "completed", "output": [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": answer]]]], "usage": ["input_tokens": 100, "output_tokens": 60, "cost": 0.001]]]))
            return response
        }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if hostedPaused, let path = request.url?.path {
                if path == "/v1/hosted/usage" {
                    let body = #"{"features":["audio","recap","ask","summary"],"stop_reason":null,"request_limits":{"ask":{"max_body_bytes":1000000,"max_part_bytes":524288,"max_input_tokens":131072,"max_output_tokens":32768,"max_parts":1}},"audio":{"used":0,"reserved":0,"limit":216000000,"reset_at_ms":1800000000000},"recap":{"used":0,"reserved":0,"limit":300,"reset_at_ms":1800000000000},"ask":{"used":300,"reserved":0,"limit":300,"reset_at_ms":1800000000000},"summary":{"used":0,"reserved":0,"limit":400,"reset_at_ms":null}}"#
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
                }
                if path.hasSuffix("/ack") {
                    return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
                }
            }
            round += 1
            try await Task.sleep(for: .milliseconds(250))
            var output: [[String: Any]] = []
            func call(_ name: String, _ arguments: [String: Any]) throws -> [String: Any] { ["type": "function_call", "call_id": "c\(round)", "name": name, "arguments": try AskTools.json(arguments)] }
            func message(_ text: String) -> [String: Any] { ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]] }
            if let demoAnswer {
                if round == 1 { output = [try call("read", ["what": "conversation", "id": "1", "parts": [], "page": ""])] }
                else { output = [message(demoAnswer)] }
            } else if actions {
                if round == 1 {
                    output = [try call("create_reminder", ["title": "Order cedar boards", "due": "2026-11-14T09:00", "list": "Deck"]),
                              try call("create_event", ["title": "Plan the deck", "start": "2026-11-15T10:00", "end": ""])]
                    output[1]["call_id"] = "event"
                } else { output = [message("Ready for you to review. Tap Open, then choose whether to save on the destination screen.")] }
            } else if hostedPaused { output = [message("Hosted fixture answer")] }
            else if round == 1 { output = [["type": "web_search_call", "id": "fixture-web", "status": "completed"], try call("read", ["what": "conversation", "id": "1", "parts": [], "page": ""])] }
            else if round == 2 {
                output = (hold ? [message("> Seal in spring. [s1]")] : []) + [try call("save_file", ["title": "Deck plan", "kind": "document", "content": "# Deck plan\n\nCedar boards: $4,800 [s1].\n\n- Five-foot stairs\n- Seal in spring", "filename": "", "encoding": "text"])]
            } else if round == 3 {
                output = [try call("save_file", ["title": "Deck costs", "kind": "chart", "content": "{\"type\":\"bar\",\"series\":[{\"name\":\"Cost\",\"points\":[{\"x\":\"Boards\",\"y\":4800},{\"x\":\"Stairs\",\"y\":1150}]}]}", "filename": "", "encoding": "text"])]
            } else {
                if hold { try await Task.sleep(for: .seconds(3600)) }
                output = [message("| Item | Cost |\n| --- | ---: |\n| Boards | $4,800 |\n\n> Seal in spring. [s1]")]

            }
            let data = try JSONSerialization.data(withJSONObject: ["id": "fixture-round-\(round)", "status": "completed", "output": output, "usage": ["input_tokens": 100, "output_tokens": 10, "cost": 0.001]])
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }
}
#endif
