import Foundation
import Combine
import FluidAudio
#if os(iOS)
import UIKit
#endif
import UserNotifications

/// The system owns transfers; this small boundary also lets relaunch tests supply surviving tasks.
@MainActor protocol ModelDownloadSession: AnyObject {
    var event: ((ModelDownloadEvent) -> Void)? { get set }
    func tasks() async -> [ModelDownloadTask]
    func start(key: String, url: URL, resumeData: Data?)
    func cancel(key: String)
}
struct ModelDownloadTask { let key: String; let received: Int64; let expected: Int64 }
enum ModelDownloadEvent {
    case progress(String, Int64, Int64)
    case finished(String, URL, HTTPURLResponse?)
    case failed(String, Error)
    case resume(String, Data?)
    case drained
}

@MainActor final class BackgroundModelSession: NSObject, ModelDownloadSession, URLSessionDownloadDelegate {
    static let identifier = RecapIdentity.id("model-downloads")
    var event: ((ModelDownloadEvent) -> Void)?
    private lazy var session = URLSession(configuration: Self.configuration(), delegate: self, delegateQueue: .main)
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = false
        config.allowsExpensiveNetworkAccess = false
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 3
        return config
    }
    func tasks() async -> [ModelDownloadTask] {
        await session.allTasks.compactMap { task in
            task.taskDescription.map { .init(key: $0, received: task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive) }
        }
    }
    func start(key: String, url: URL, resumeData: Data?) {
        let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
        task.taskDescription = key; task.resume()
    }
    func cancel(key: String) {
        session.getAllTasks { tasks in
            for case let task as URLSessionDownloadTask in tasks where task.taskDescription == key {
                task.cancel { data in Task { @MainActor in self.event?(.resume(key, data)) } }
            }
        }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                               didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            if let key = downloadTask.taskDescription { event?(.progress(key, totalBytesWritten, totalBytesExpectedToWrite)) }
        }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // URLSession removes location on return. Reconciliation and the move are synchronous on its main delegate queue.
        MainActor.assumeIsolated {
            if let key = downloadTask.taskDescription { event?(.finished(key, location, downloadTask.response as? HTTPURLResponse)) }
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            if let error, let key = task.taskDescription { event?(.failed(key, error)) }
        }
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { event?(.drained) }
    }
}

@MainActor final class ModelDownloadNotifications {
    let foreground: @MainActor () -> Bool
    let center: any EveningNotificationCenter
    init(foreground: (@MainActor () -> Bool)? = nil,
         center: any EveningNotificationCenter = SystemEveningNotificationCenter()) {
        #if os(iOS)
        self.foreground = foreground ?? { UIApplication.shared.applicationState != .background }
        #else
        self.foreground = foreground ?? { true }
        #endif
        self.center = center
    }
    func requestPermission() async {
        if await center.authorization() == .notDetermined { _ = try? await center.requestAuthorization() }
    }
    func completed(model: ParakeetModel, success: Bool) async {
        guard !foreground(), NotificationAuthorization.allowed(await center.authorization()), !foreground() else { return }
        let request = UNNotificationRequest(identifier: "model-download-" + model.rawValue, content: Self.content(model: model, success: success), trigger: nil)
        if (try? await center.add(request)) != nil { NotificationDiagnostics.recordPosted(request, source: "model_download") }
    }
    /// A finished download is routine progress: silent and passive. Only a failure, which needs the owner, keeps its sound.
    static func content(model: ParakeetModel, success: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = success ? "Model downloaded" : "Model download failed"
        content.body = success ? "\(model.title) is ready." : "\(model.title) couldn’t download. Retry in Settings."
        if success {
            content.sound = nil
            content.interruptionLevel = .passive
        } else {
            content.sound = .default
        }
        return content
    }
}

@MainActor final class ModelDownloadStore: ObservableObject {
    enum Phase: String, Codable { case preparing, downloading, paused, failed, downloaded }
    struct Job: Codable {
        var key = UUID().uuidString
        var url: URL
        var path: String? // nil is a paginated repository listing, also downloaded by the background session.
        var size: Int64 = 0
        var received: Int64 = 0
        var done = false
        var resumeData: Data?
    }
    struct Record: Codable {
        var phase: Phase = .preparing
        var jobs: [Job] = []
        var listed = false
        var received: Int64 { jobs.filter { $0.path != nil }.reduce(0) { $0 + ($1.done ? $1.size : min($1.received, $1.size)) } }
        var size: Int64 { jobs.filter { $0.path != nil }.reduce(0) { $0 + $1.size } }
        var fraction: Double { size > 0 ? min(1, Double(received) / Double(size)) : 0 }
        var active: Bool { phase == .preparing || phase == .downloading }
    }
    @Published private(set) var records: [ParakeetModel: Record] = [:]
    private let root: URL
    private let ledger: URL
    private let session: any ModelDownloadSession
    private let notifications: ModelDownloadNotifications
    private var attached = false
    private var attaching: Task<Void, Never>?
    private var running: Set<String> = []
    private var backgroundCompletion: (() -> Void)?
    private var pendingNotifications: [Task<Void, Never>] = []
    var changed: (() -> Void)?
    init(root: URL, session: any ModelDownloadSession, notifications: ModelDownloadNotifications? = nil) throws {
        self.root = root; self.session = session; self.notifications = notifications ?? ModelDownloadNotifications()
        try ParakeetRuntime.excludeFromBackup(root)
        ledger = root.appendingPathComponent("downloads.json")
        if FileManager.default.fileExists(atPath: ledger.path) {
            let saved = try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: ledger))
            records = Dictionary(uniqueKeysWithValues: saved.compactMap { key, value in ParakeetModel(rawValue: key).map { ($0, value) } })
        }
        session.event = { [weak self] in self?.receive($0) }
    }
    func reattach() async {
        if let attaching { await attaching.value; return }
        guard !attached else { return }
        let task = Task { @MainActor in
            let live = await session.tasks()
            running = Set(live.map(\.key))
            for task in live { progress(task.key, task.received, task.expected) }
            let owned = Set(records.values.filter(\.active).flatMap { $0.jobs.filter { !$0.done }.map(\.key) })
            for key in running.subtracting(owned) { session.cancel(key: key) }
            attached = true
            for model in ParakeetModel.allCases where records[model]?.active == true { enqueue(model) }
            changed?()
        }
        attaching = task; await task.value; attaching = nil
    }
    func start(_ model: ParakeetModel) async throws {
        await reattach()
        if isReady(model) { return }
        if records[model]?.active == true { return }
        if records[model] == nil {
            let repo = model.repo
            let url = URL(string: "https://huggingface.co/api/models/\(repo.remotePath)/tree/\(repo.revision)?recursive=true&limit=1000")!
            records[model] = Record(jobs: [Job(url: url)])
        } else {
            // A cancelled attempt can deliver its completion after Retry. Give the new attempt
            // fresh identities so that late callbacks cannot fail it or replace its resume data.
            for index in records[model]!.jobs.indices where !records[model]!.jobs[index].done {
                records[model]?.jobs[index].key = UUID().uuidString
            }
            let listed = records[model]?.listed == true
            records[model]?.phase = listed ? .downloading : .preparing
        }
        do { try save() } catch { fail(model); throw error }
        enqueue(model); changed?()
    }
    func cancel(_ model: ParakeetModel) {
        guard var record = records[model], record.active else { return }
        record.phase = .paused; records[model] = record
        for job in record.jobs where !job.done && running.contains(job.key) { session.cancel(key: job.key) }
        persistOrFail(model); changed?()
    }
    func remove(_ model: ParakeetModel) throws {
        guard records[model]?.active != true else { return }
        if let record = records[model] { for job in record.jobs where !job.done { session.cancel(key: job.key) } }
        try model.remove(in: root); records[model] = nil; try save(); changed?()
    }
    func isReady(_ model: ParakeetModel) -> Bool {
        if let record = records[model], record.phase != .downloaded { return false }
        return model.isCached(in: root)
    }
    func requestPermission() async { await notifications.requestPermission() }
    func handleBackgroundEvents(completion: @escaping () -> Void) {
        backgroundCompletion = completion
        Task { await reattach() }
    }
    private func save() throws {
        let saved = Dictionary(uniqueKeysWithValues: records.map { ($0.key.rawValue, $0.value) })
        try JSONEncoder().encode(saved).write(to: ledger, options: [.atomic])
    }
    private func persistOrFail(_ model: ParakeetModel) {
        do { try save() } catch { fail(model) }
    }
    private func enqueue(_ model: ParakeetModel) {
        guard let record = records[model], record.active else { return }
        for job in record.jobs where !job.done && (record.listed || job.path == nil) && !running.contains(job.key) {
            running.insert(job.key)
            session.start(key: job.key, url: job.url, resumeData: job.resumeData)
        }
        finishIfReady(model)
    }
    private func locate(_ key: String) -> (ParakeetModel, Int)? {
        for (model, record) in records { if let index = record.jobs.firstIndex(where: { $0.key == key }) { return (model, index) } }
        return nil
    }
    private func progress(_ key: String, _ received: Int64, _ expected: Int64) {
        guard let (model, index) = locate(key), records[model]?.active == true else { return }
        records[model]?.jobs[index].received = max(0, received)
        // The persisted manifest describes the complete file. A resumed request may
        // report only its remaining response length; it must not shrink that denominator.
        changed?()
    }
    func receive(_ event: ModelDownloadEvent) {
        switch event {
        case let .progress(key, received, expected): progress(key, received, expected)
        case let .resume(key, data):
            running.remove(key)
            if let (model, index) = locate(key), records[model]?.jobs[index].done == false {
                records[model]?.jobs[index].resumeData = data; persistOrFail(model)
                if records[model]?.active == true { enqueue(model) }
            }
        case let .failed(key, error):
            running.remove(key)
            guard let (model, index) = locate(key), records[model]?.jobs[index].done == false else { return }
            if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                records[model]?.jobs[index].resumeData = data
            }
            // Explicit cancellation is a paused download, not a failure notification.
            if records[model]?.active == true { fail(model) } else { persistOrFail(model) }
        case let .finished(key, location, response):
            running.remove(key)
            guard let (model, index) = locate(key), records[model]?.jobs[index].done == false else { return }
            do {
                guard let response, (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
                let job = records[model]!.jobs[index]
                if let path = job.path {
                    let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
                    guard (attributes[.size] as? NSNumber)?.int64Value == job.size else { throw URLError(.badServerResponse) }
                    let destination = model.directory(in: root).appendingPathComponent(path)
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                    try FileManager.default.moveItem(at: location, to: destination)
                } else {
                    let page = try JSONDecoder().decode([TreeEntry].self, from: Data(contentsOf: location))
                    try append(page, model: model)
                    if let next = Self.nextPage(response) {
                        guard !records[model]!.jobs.contains(where: { $0.url == next }) else { throw URLError(.badServerResponse) }
                        records[model]?.jobs.append(Job(url: next))
                    } else {
                        records[model]?.listed = true
                        if records[model]?.active == true { records[model]?.phase = .downloading }
                        guard records[model]!.jobs.contains(where: { $0.path != nil }) else { throw URLError(.zeroByteResource) }
                    }
                }
                records[model]?.jobs[index].done = true
                records[model]?.jobs[index].resumeData = nil
                try save(); enqueue(model); changed?()
            } catch { fail(model) }
        case .drained:
            let callback = backgroundCompletion; backgroundCompletion = nil
            let pending = pendingNotifications; pendingNotifications = []
            Task { for task in pending { await task.value }; callback?() }
        }
    }
    struct TreeEntry: Decodable { let type: String; let path: String; let size: Int64? }
    private func append(_ page: [TreeEntry], model: ParakeetModel) throws {
        let prefix = model.repo.subPath.map { $0 + "/" } ?? ""
        let required = ModelNames.ASR.requiredModelsV3().union([ModelNames.ASR.vocabularyFile])
        for entry in page where entry.type == "file" {
            let path: String
            if !prefix.isEmpty, entry.path.hasPrefix(prefix) { path = String(entry.path.dropFirst(prefix.count)) }
            else if entry.path == ModelNames.ASR.vocabularyFile { path = entry.path }
            else if prefix.isEmpty { path = entry.path }
            else { continue }
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.contains(".."), !components.contains(""), let first = components.first,
                  required.contains(String(first)), let size = entry.size, size > 0 else { continue }
            if records[model]!.jobs.contains(where: { $0.path == path }) { continue }
            let url = URL(string: "https://huggingface.co/\(model.repo.remotePath)/resolve/\(model.repo.revision)/\(entry.path)")!
            records[model]?.jobs.append(Job(url: url, path: path, size: size))
        }
    }
    static func nextPage(_ response: HTTPURLResponse) -> URL? {
        guard let links = response.value(forHTTPHeaderField: "Link") else { return nil }
        for part in links.components(separatedBy: ",") where part.contains("rel=\"next\"") {
            if let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">") { return URL(string: String(part[part.index(after: start)..<end])) }
        }
        return nil
    }
    private func finishIfReady(_ model: ParakeetModel) {
        guard let record = records[model], record.active, record.listed, record.jobs.allSatisfy(\.done) else { return }
        guard model.isCached(in: root) else { fail(model); return }
        records[model]?.phase = .downloaded
        do { try save() } catch { fail(model); return }
        notify(model, success: true); changed?()
    }
    private func fail(_ model: ParakeetModel) {
        let wasActive = records[model]?.active == true
        records[model]?.phase = .failed
        for job in records[model]?.jobs ?? [] where !job.done && running.contains(job.key) { session.cancel(key: job.key) }
        try? save()
        if wasActive { notify(model, success: false) }
        changed?()
    }
    private func notify(_ model: ParakeetModel, success: Bool) {
        pendingNotifications.append(Task { await notifications.completed(model: model, success: success) })
    }
}
