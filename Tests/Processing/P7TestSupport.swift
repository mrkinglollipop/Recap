import XCTest
import GRDB
@testable import Recap

// Slice P7's fakes. They stand in only for the language model, the Keychain, the HTTP layer,
// the network path, the notification centre and time. Every name starts with P7 so nothing
// collides with the shared helpers in `ProcessingTestSupport.swift`, which these tests reuse
// unchanged (`QueueFixture`, `FakeProcessingHTTP`, `MemoryPauses`, `Flag`, `Box`, ...).

/// A gate that ignores cancellation: `wait()` returns only once `open()` was called.
final class P7Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if opened { lock.unlock(); continuation.resume() } else { waiters.append(continuation); lock.unlock() }
        }
    }
    func open() {
        lock.lock(); opened = true; let pending = waiters; waiters = []; lock.unlock()
        pending.forEach { $0.resume() }
    }
}

/// Waits (by polling) until `condition` holds, or fails after about two seconds.
func p7WaitUntil(_ message: String = "condition", file: StaticString = #filePath, line: UInt = #line, _ condition: () async throws -> Bool) async rethrows {
    for _ in 0..<400 {
        if try await condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail("timed out waiting for \(message)", file: file, line: line)
}

/// A fake `LocalExtractor` for the runner: records each input and answers from a closure.
final class P7FakeExtractor: LocalExtractor, @unchecked Sendable {
    let engine: LocalEngine = .appleFM
    let modelName: String
    let usesHeavyModelLease = false
    let available = Box(true)
    private let lock = NSLock()
    private var recorded: [LocalExtractionInput] = []
    var run: (LocalExtractionInput) async throws -> LocalExtractionOutput?
    init(modelName: String = "fake-system", run: @escaping (LocalExtractionInput) async throws -> LocalExtractionOutput? = P7FakeExtractor.standard) {
        self.modelName = modelName; self.run = run
    }
    var inputs: [LocalExtractionInput] { lock.lock(); defer { lock.unlock() }; return recorded }
    func isAvailable() async -> Bool { available.value }
    func extract(_ input: LocalExtractionInput) async throws -> LocalExtractionOutput? {
        lock.lock(); recorded.append(input); lock.unlock()
        return try await run(input)
    }
    /// One fact citing the first line, a title and a gist.
    static func standard(_ input: LocalExtractionInput) -> LocalExtractionOutput {
        LocalExtractionOutput(title: "Device title", gist: "Device gist", items: [
            .init(evidence: "quoted", kind: "fact", text: "Device fact", direction: "none", dueDate: "", confidence: "medium", sources: [input.lines[0].source])])
    }
}

/// A fake model session: token counts and replies from closures; every prompt recorded.
final class P7FakeSession: LocalModelSession, @unchecked Sendable {
    let contextSize: Int
    var overhead: (LocalModelCall) throws -> Int = { _ in 0 }
    var tokens: (String) throws -> Int
    var windowReply: (String) async throws -> LocalWindowReply
    var summaryReply: (String) async throws -> LocalSummaryReply = { _ in LocalSummaryReply(title: "Whole title", gist: "Whole gist") }
    /// Runs before each line or header count; a test can hold a count here (fix 2).
    var beforeCount: (String) async -> Void = { _ in }
    private let lock = NSLock()
    private var windows: [String] = [], summaries: [String] = []
    var windowPrompts: [String] { lock.lock(); defer { lock.unlock() }; return windows }
    var summaryPrompts: [String] { lock.lock(); defer { lock.unlock() }; return summaries }
    init(contextSize: Int = 90, tokens: @escaping (String) throws -> Int = { $0.hasPrefix("\n") ? 10 : 5 },
         windowReply: @escaping (String) async throws -> LocalWindowReply = { _ in LocalWindowReply(title: "T", gist: "G", items: []) }) {
        self.contextSize = contextSize; self.tokens = tokens; self.windowReply = windowReply
    }
    func overheadTokens(_ call: LocalModelCall) async throws -> Int { try overhead(call) }
    func tokenCount(_ text: String) async throws -> Int { await beforeCount(text); return try tokens(text) }
    func window(_ prompt: String) async throws -> LocalWindowReply {
        lock.lock(); windows.append(prompt); lock.unlock()
        return try await windowReply(prompt)
    }
    func summary(_ prompt: String) async throws -> LocalSummaryReply {
        lock.lock(); summaries.append(prompt); lock.unlock()
        return try await summaryReply(prompt)
    }
}

/// A fake heavy engine standing in for Qwen on MLX (not built in P7): it takes the lease.
final class P7HeavyEngine: LocalModelEngine, @unchecked Sendable {
    let engine: LocalEngine
    let modelName: String
    let usesHeavyModelLease: Bool
    let session: P7FakeSession
    let loads = Box(0), unloads = Box(0), unloadStarted = Box(0)
    var unloadThrows = false
    var unloadGate: P7Gate?
    init(heavy: Bool = true, session: P7FakeSession = P7FakeSession()) {
        engine = heavy ? .qwenMLX : .appleFM; modelName = heavy ? "fake-qwen" : "fake-system"; usesHeavyModelLease = heavy; self.session = session
    }
    func isAvailable() async -> Bool { true }
    func load() async throws -> any LocalModelSession { loads.value += 1; return session }
    func unload() async throws {
        unloadStarted.value += 1
        if let unloadGate { await unloadGate.wait() }
        unloads.value += 1
        if unloadThrows { throw LocalModelError.failed("unload") }
    }
}

/// Pauses that run a closure each time the transport consults them (in `pick`).
final class P7Pauses: ProcessingPausing {
    let inner = MemoryPauses()
    var onConsult: () -> Void = {}
    func pause(provider: ProcessingProvider, model: String) -> ProviderError? { onConsult(); return inner.pause(provider: provider, model: model) }
    func pauseProvider(_ provider: ProcessingProvider, _ reason: ProviderError) { inner.pauseProvider(provider, reason) }
    func pauseModel(_ provider: ProcessingProvider, model: String, _ reason: ProviderError) { inner.pauseModel(provider, model: model, reason) }
    func clearProvider(_ provider: ProcessingProvider) { inner.clearProvider(provider) }
    func clearModel(_ provider: ProcessingProvider, model: String) { inner.clearModel(provider, model: model) }
}

/// A key store that counts reads; the value is `TestProviderSecrets.value` only.
final class P7RecordingKeys: ProviderKeyStoring, @unchecked Sendable {
    let reads = Box(0)
    func save(_ key: String, for provider: ProcessingProvider) throws {}
    func read(for provider: ProcessingProvider) throws -> String? { reads.value += 1; return TestProviderSecrets.value }
    func contains(_ provider: ProcessingProvider) throws -> Bool { true }
    func delete(for provider: ProcessingProvider) throws {}
}

/// Records every request a `URLSession` built over it would make, and fails it.
final class P7RecordingProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var recorded: [String] = []
    static var requests: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    static func reset() { lock.lock(); recorded = []; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.recorded.append(request.url?.absoluteString ?? ""); Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// A network path whose reports the test sends.
final class P7FakePaths: NetworkPathWatching, @unchecked Sendable {
    private(set) var handler: (@Sendable (Bool) -> Void)?
    var started: Bool { handler != nil }
    func start(_ handler: @escaping @Sendable (Bool) -> Void) { self.handler = handler }
    func cancel() { handler = nil }
    func report(_ satisfied: Bool) { handler?(satisfied) }
}

extension QueueFixture {
    /// A runner over this fixture's store, with injected switch, foreground, clock and uids.
    func p7Runner(_ extractors: [any LocalExtractor], onDevice: Flag = Flag(), active: Box<Bool> = Box(true),
                  clock: Box<Int64>, pauses: ProcessingPausing? = nil,
                  applyHook: @escaping (Int64) throws -> Void = { _ in }) -> LocalExtractorRunner {
        // Unique across runners over one database (`item.uid` is UNIQUE).
        let uids = Box(0), prefix = UUID().uuidString.prefix(8)
        return LocalExtractorRunner(store: store, extractors: extractors, pauses: pauses ?? self.pauses,
                                    isActive: { active.value }, isOnDeviceOnly: { onDevice.value },
                                    now: { clock.value }, makeUID: { uids.value += 1; return "device-\(prefix)-\(uids.value)" },
                                    applyHook: applyHook)
    }
    /// A closed conversation of `lines` (text, start, end); its `new` job is created at
    /// `closedAt` (default: 200 s after its last line), the "closed at" of decision 4.
    @discardableResult
    func p7Conversation(_ lines: [(String, Int64, Int64)], closedAt: Int64? = nil) throws -> Int64 {
        now = closedAt ?? (lines.map(\.2).max()! + 200_000)
        return try conversation(lines)
    }
    func scalar<T: DatabaseValueConvertible>(_ sql: String, _ arguments: StatementArguments = []) throws -> T? {
        try database.queue.read { try T.fetchOne($0, sql: sql, arguments: arguments) }
    }
}
