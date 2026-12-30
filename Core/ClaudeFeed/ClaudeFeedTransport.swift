import Foundation

struct ClaudeFeedPayload: Codable, Equatable {
    var title: String?
    var markdown: String?
    var text: String?
    var date: String?
    var people: [String]?
    var topics: [String]?
    var speakers: [String]?
    var url: String?
    var content_type: String?
    var size_bytes: Int64?
    var max_bytes: Int64?
    var by: String?
    var conversation_id: String?
    var folder_id: String?
    var id: String?
    var changes: [String: ClaudeJSON]?
    var idx: Int?
    /// fix_transcript (FXC): the mirrored line Claude addressed. Absent on items queued before FXC.
    var anchor: ClaudeFeedLineAnchor?
    var owner: String?
    var person: String?
    var due: String?
    var status: String?
    var topic_ids: [String]?
    var notes: String?
    var follow_up_id: String?
    var start: String?
    var end: String?
    var location: String?
    /// PRF1 slice 5: update_person's one typed profile operation (never together with `changes`).
    var profile: ClaudeFeedProfileEdit?
    /// The fact revision the mirror held when the server queued `profile`; the phone applies only while it still matches.
    var base_revision: Int64?
    /// What the mirror held for the fields a replacing edit changes (recap title/gist, a person's name/aliases, a
    /// conversation's `topic_ids`) when the server queued it. The phone applies the edit only while it still holds that.
    var base: [String: ClaudeJSON]?
}
/// PRF1 slice 5: one profile correction from the connector, applied through the owner's own profile operations.
struct ClaudeFeedProfileEdit: Codable, Equatable {
    /// add, edit, remove, move, stop_learning or set_kind.
    var op: String
    var fact_id: String?
    var field: String?
    var value: String?
    var to_person: String?
    var kind: String?
    var revision: Int64?
}
/// The mirror's view of one transcript line: start relative to the conversation start, label-free text.
struct ClaudeFeedLineAnchor: Codable, Equatable {
    var start_ms: Int64
    var text: String
}
struct ClaudeFeedItem: Codable, Equatable {
    let id: Int64
    let kind: String
    let payload: ClaudeFeedPayload
    var created_at: Int64 = 0
}
struct ClaudeFeedPage: Codable {
    let items: [ClaudeFeedItem]
    let next_after: Int64
    let has_more: Bool
}
protocol ClaudeFeedTransport {
    func pull(after: Int64, session: AccountSession) async throws -> ClaudeFeedPage
    func acknowledge(id: Int64, state: String, reason: String?, session: AccountSession) async throws
    func register(token: String, environment: String, session: AccountSession) async throws
}
enum ClaudeFeedError: Error { case response, writer, signedOut, unsupportedKind, invalidPage }
struct ClaudeFeedRejection: Error { let reason: String }

struct ClaudeFeedHTTP: ClaudeFeedTransport {
    let http: any AccountHTTPTransport
    var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    init(http: any AccountHTTPTransport = AccountURLSession(), baseURL: URL? = nil) {
        self.http = http; self.pinnedBaseURL = baseURL
    }
    private func send(_ path: String, after: Int64? = nil, body: [String: String]? = nil, session: AccountSession) async throws -> Data {
        var components = URLComponents(url:baseURL.appendingPathComponent(path),resolvingAgainstBaseURL:false)!
        if let after { components.queryItems = [URLQueryItem(name:"after",value:String(after))] }
        var request = URLRequest(url:components.url!); request.httpMethod = body == nil ? "GET" : (path == "v1/me/push-token" ? "PUT" : "POST")
        request.httpBody = try body.map { try JSONEncoder().encode($0) }
        request.setValue("Bearer " + session.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        let (data,response) = try await http.data(for:request)
        guard let response = response as? HTTPURLResponse else { throw ClaudeFeedError.response }
        if response.statusCode == 401 { throw ClaudeFeedError.signedOut }
        if response.statusCode == 409 { throw ClaudeFeedError.writer }
        guard (200..<300).contains(response.statusCode) else { throw ClaudeFeedError.response }
        return data
    }
    func pull(after: Int64, session: AccountSession) async throws -> ClaudeFeedPage {
        try JSONDecoder().decode(ClaudeFeedPage.self,from:await send("v1/feed",after:after,session:session))
    }
    func acknowledge(id: Int64, state: String, reason: String?, session: AccountSession) async throws {
        var body = ["state":state]; body["reason"] = reason
        _ = try await send("v1/feed/\(id)/ack",body:body,session:session)
    }
    func register(token: String, environment: String, session: AccountSession) async throws {
        _ = try await send("v1/me/push-token",body:["token":token,"environment":environment],session:session)
    }
}
