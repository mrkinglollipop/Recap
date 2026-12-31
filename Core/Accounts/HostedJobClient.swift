import Foundation

struct HostedJobReceipt: Decodable {
    let id: UUID
    let kind: HostedJobKind?
    let state: HostedJobState
    let partCount: Int
    let error: String?

    private enum CodingKeys: String, CodingKey { case id = "job_id", kind, state, partCount = "part_count", error }
    private struct Envelope: Decodable { let job: HostedJobReceipt }

    static func decode(_ data: Data, for job: HostedStoredJob) throws -> Self {
        let receipt = try JSONDecoder().decode(Envelope.self, from: data).job
        guard receipt.id == job.id,
              receipt.kind == job.kind || (receipt.kind == nil && receipt.state == .cancelled && receipt.partCount == 0),
              (0...(job.kind == .summary ? 1 : 64)).contains(receipt.partCount),
              receipt.state != .ready || receipt.partCount > 0 else { throw HostedJobClient.Failure.invalidResponse }
        return receipt
    }
}

protocol HostedJobRemote {
    func lookup(_ job: HostedStoredJob) async throws -> HostedJobReceipt
    func submit(_ job: HostedStoredJob) async throws -> HostedJobReceipt
    func result(_ job: HostedStoredJob, part: Int) async throws -> String
    func acknowledge(_ job: HostedStoredJob, outcome: HostedJobOutcome) async throws
    func cancel(_ job: HostedStoredJob) async throws
}

struct HostedJobClient: HostedJobRemote {
    enum Failure: Error, Equatable { case noAccess, unknownHostedJob, invalidResponse, invalidResult, refused(status: Int, code: String?) }
    private struct APIError: Decodable { let error: String }
    private struct Acknowledgement: Encodable { let outcome: HostedJobOutcome }
    private struct Completion: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String }
            let message: Message
            let finishReason: String
            private enum CodingKeys: String, CodingKey { case message, finishReason = "finish_reason" }
        }
        let choices: [Choice]
    }

    let configuration: HostedCloudConfiguration
    /// Recheck the job's conversation privacy and current processing mode before every call.
    let access: (HostedStoredJob) async throws -> HostedCloudMembership?
    let http: any AccountHTTPTransport
    var onResponse: ((HTTPURLResponse, Data) -> Void)? = nil
    var authorizeSubmission: ((HostedStoredJob) throws -> Bool)? = nil

    init(configuration: HostedCloudConfiguration, http: any AccountHTTPTransport = AccountURLSession(timeout: 20),
         access: @escaping (HostedStoredJob) async throws -> HostedCloudMembership?) {
        self.configuration = configuration
        self.access = access
        self.http = http
    }

    func lookup(_ job: HostedStoredJob) async throws -> HostedJobReceipt {
        let data = try await send(job, method: "GET", success: [200], lookup: true, allowInactive: true)
        return try HostedJobReceipt.decode(data, for: job)
    }

    func submit(_ job: HostedStoredJob) async throws -> HostedJobReceipt {
        guard let body = job.body else { throw Failure.invalidResponse }
        let data = try await send(job, method: "PUT", body: body, success: [200, 202])
        return try HostedJobReceipt.decode(data, for: job)
    }

    func result(_ job: HostedStoredJob, part: Int) async throws -> String {
        let data = try await send(job, method: "GET", suffix: "/result/\(part)", success: [200], allowInactive: true)
        guard let reply = try? JSONDecoder().decode(Completion.self, from: data),
              reply.choices.count == 1, let only = reply.choices.first, only.finishReason == "stop",
              !only.message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalidResult }
        return only.message.content
    }

    func acknowledge(_ job: HostedStoredJob, outcome: HostedJobOutcome) async throws {
        _ = try await send(job, method: "POST", suffix: "/ack", body: JSONEncoder().encode(Acknowledgement(outcome: outcome)),
                           success: [204], allowInactive: true)
    }

    func cancel(_ job: HostedStoredJob) async throws {
        let data = try await send(job, method: "DELETE", success: [200], allowInactive: true)
        let receipt = try HostedJobReceipt.decode(data, for: job)
        guard receipt.state == .cancelled else { throw Failure.invalidResponse }
    }

    private func send(_ job: HostedStoredJob, method: String, suffix: String = "", body: Data? = nil,
                      success: Set<Int>, lookup: Bool = false, allowInactive: Bool = false) async throws -> Data {
        guard let membership = try await access(job), allowInactive || membership.active, membership.session.accountID == job.scope.accountID,
              configuration.origin == job.scope.origin, membership.origin == job.scope.origin else { throw Failure.noAccess }
        let url = configuration.origin.appendingPathComponent("v1/hosted/jobs/\(job.id.uuidString.lowercased())\(suffix)")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Bearer " + membership.session.token, forHTTPHeaderField: "Authorization")
        if method == "PUT", let authorizeSubmission, try !authorizeSubmission(job) { throw Failure.noAccess }
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        onResponse?(response, data)
        if success.contains(response.statusCode) { return data }
        let code = response.mimeType == "application/json" ? (try? JSONDecoder().decode(APIError.self, from: data))?.error : nil
        if lookup && response.statusCode == 404 && code == "hosted-job-not-found" { throw Failure.unknownHostedJob }
        throw Failure.refused(status: response.statusCode, code: code)
    }
}
