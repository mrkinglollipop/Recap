import XCTest
import GRDB
@testable import Recap

final class AskToolFixture {
    let made: MadeFixture
    var database: RecapDatabase { made.database }
    var asks: AskStore { made.store }
    var tools: AskTools { AskTools(database: database, asks: asks, timeZone: TimeZone(secondsFromGMT: 0)!) }
    let exchange: AskService.ExchangeID
    init() throws {
        let fixture = try MadeFixture(onDisk: true)
        made = fixture
        exchange = try fixture.database.queue.write { db in
            let ids = try fixture.store.beginExchange(db, threadID: nil, question: "Tell me", scope: .everything, scopeLabel: "Everything")
            return .init(threadID: ids.threadID, id: ids.exchangeID, uid: ids.exchangeUID)
        }
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1793718900,1793718905,'Dan: deck banana plans','fixture')")
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(2,'Dan'); INSERT INTO thread(id,title) VALUES(2,'Deck'); INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,2,1); INSERT INTO conversation_thread VALUES(1,2,1)")
        }
    }
    func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
    func call(_ name: String, _ args: [String: Any], state: inout AskTools.State) throws -> [String: Any] {
        let result = try tools.run(call: .init(callID: "c", name: name, arguments: AskTools.json(args)), exchangeID: exchange.id, exchangeUID: exchange.uid, state: &state)
        return try Self.object(Data(result.utf8))
    }
    func confirmFiles() throws {
        for action in try AskActionStore(database: database).actions(threadID: exchange.threadID) where action.kind == "save_file" && action.state == "proposed" {
            try AskLocalActions(database: database).apply(uid: action.uid)
        }
    }
    static func object(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }
    func service(_ http: any AskHTTP, onDevice: Bool = false, device: any AskDeviceEngine = AppleAskDeviceEngine()) -> AskService {
        AskService(database: database, asks: asks, http: http, keys: Keys(), provider: .openrouter, device: device, isOnDeviceOnly: { onDevice })
    }
    struct Keys: ProviderKeyStoring {
        func read(for provider: ProcessingProvider) throws -> String? { "test-placeholder" }
        func save(_ key: String, for provider: ProcessingProvider) throws {}
        func contains(_ provider: ProcessingProvider) throws -> Bool { provider == .openrouter }
        func delete(for provider: ProcessingProvider) throws {}
    }
    static func response(text: String = "", calls: [[String: Any]] = [], extra: [String] = [], status: String = "completed") -> Data {
        let message = try! AskTools.json(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]])
        let outputs = extra + calls.map { try! AskTools.json($0) } + (text.isEmpty ? [] : [message])
        return Data(("{\"id\":\"r\",\"status\":\"\(status)\",\"output\":[" + outputs.joined(separator: ",") + "],\"usage\":{\"input_tokens\":100,\"output_tokens\":10,\"cost\":0.001}}").utf8)
    }
    static func function(_ name: String, _ args: [String: Any], id: String = "c") -> [String: Any] {
        ["type": "function_call", "call_id": id, "name": name, "arguments": try! AskTools.json(args)]
    }
    static let read: [String: Any] = ["what": "conversation", "id": "1", "parts": [], "page": ""]
    static let save: [String: Any] = ["title": "Notes", "kind": "document", "content": "# Deck\nSaved [s1]", "filename": "", "encoding": "text"]
}
actor AskFakeHTTP: AskHTTP {
    let responses: [Data]
    var requests: [URLRequest] = []
    var waitAtEnd: Bool
    var waiting = false
    init(_ responses: [Data] = [], waitAtEnd: Bool = false) { self.responses = responses; self.waitAtEnd = waitAtEnd }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if requests.count > responses.count && waitAtEnd {
            waiting = true
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        }
        guard requests.count <= responses.count else { throw ProviderError.transport }
        return (responses[requests.count - 1], HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func count() -> Int { requests.count }
    func all() -> [URLRequest] { requests }
    func isWaiting() -> Bool { waiting }
}
