import Foundation

/// The search screen's state. Its only dependency is a `KeywordSearch`: it reads, it never writes,
/// and the field only searches.
@MainActor
final class SearchModel: ObservableObject {
    struct Outcome: Equatable {
        let query: String
        let result: OwnerSearchResult
    }
    @Published private(set) var query = ""
    @Published private(set) var outcome: Outcome?
    @Published private(set) var failed = false
    /// Search by meaning (audit F2): cards for lines that match the query's meaning but not its words. Empty while
    /// it runs, without consent, offline, or when it finds nothing new.
    @Published private(set) var meaning: [KeywordSearch.Group] = []

    #if DEBUG
    /// Test-only observation points (not compiled into Release): `reachedQueue(text)` fires when a query is about to
    /// start its search, `finished(text)` when that search has run or been skipped. They let a test wait for exact
    /// events instead of sleeping.
    struct TestHooks {
        var reachedQueue: @Sendable (String) -> Void = { _ in }
        var finished: @Sendable (String) -> Void = { _ in }
    }
    var testHooks: TestHooks?
    #endif

    private let debounce: Duration
    private let run: @Sendable (String) throws -> OwnerSearchResult
    private let meaningRun: SearchMeaning?
    /// Extra quiet time after the exact search before asking the server, so typing doesn't send a request per word.
    private let meaningPause: Duration
    private var task: Task<Void, Never>?
    private var generation = 0

    /// `run` is a test seam; when nil the model calls the owner-search entry of `search`. `includeHidden` follows
    /// Home's Show Hidden: hidden conversations are searched only while Home lists them.
    init(search: KeywordSearch, debounce: Duration, includeHidden: Bool = false, run: (@Sendable (String) throws -> OwnerSearchResult)? = nil,
         meaning: SearchMeaning? = nil, meaningPause: Duration = .milliseconds(600)) {
        self.debounce = debounce
        self.meaningRun = meaning
        self.meaningPause = meaningPause
        self.run = run ?? { try search.ownerSearch($0, includeHidden: includeHidden) }
    }

    /// Typing: search after the debounce. A newer query cancels the older one.
    func setQuery(_ text: String) {
        query = text
        schedule(delay: debounce)
    }
    /// Submit searches at once.
    func submit() { schedule(delay: .zero) }

    /// The Nth matching line in card order (newest card first, lines in time order), for the DEBUG launch flag.
    func hit(at index: Int) -> KeywordSearch.Hit? {
        let hits = outcome?.result.groups.flatMap(\.hits) ?? []
        return hits.indices.contains(index) ? hits[index] : nil
    }
    /// Resolves once the latest scheduled search has finished or been cancelled.
    func settle() async { await task?.value }

    /// Opens a hit through the screen's callback. True means the screen should dismiss itself; false (no
    /// Home recap holds the line) leaves the screen as it is.
    func open(_ hit: KeywordSearch.Hit, onOpen: (_ segmentID: Int64, _ startMilliseconds: Int64, _ importUID: String?) -> Bool) -> Bool {
        onOpen(hit.anchor.segmentID, hit.anchor.start, hit.importUID)
    }

    private func schedule(delay: Duration) {
        task?.cancel()
        generation += 1
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { task = nil; outcome = nil; failed = false; meaning = []; return }
        if outcome?.query != text { meaning = [] }
        let generation = generation, run = run, meaningRun = meaningRun, meaningPause = meaningPause
        task = Task(priority: .userInitiated) { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            // The search runs as a child of this task, off the main actor, so cancelling this task is visible to it:
            // a superseded query is skipped before its SQL (and again inside the database read, see `KeywordSearch`).
            #if DEBUG
            self?.testHooks?.reachedQueue(text)
            #endif
            let value = await Self.execute(run, text)
            #if DEBUG
            self?.testHooks?.finished(text)
            #endif
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            switch value {
            case .success(let result): outcome = Outcome(query: text, result: result); failed = false
            case .failure(let error):
                if error is CancellationError { return }
                outcome = nil; failed = true; meaning = []; return
            }
            guard let meaningRun else { return }
            if delay > .zero {
                do { try await Task.sleep(for: meaningPause) } catch { return }
            }
            let shown = Set(outcome?.result.groups.flatMap(\.hits).map(KeywordSearch.key) ?? [])
            let groups = await meaningRun.run(text, shown)
            guard !Task.isCancelled, self.generation == generation else { return }
            meaning = groups
        }
    }
    /// Runs off the main actor (a nonisolated async function), and not at all when already cancelled.
    private nonisolated static func execute(_ run: @Sendable (String) throws -> OwnerSearchResult, _ text: String) async -> Result<OwnerSearchResult, Error> {
        if Task.isCancelled { return .failure(CancellationError()) }
        return Result { try run(text) }
    }
}
