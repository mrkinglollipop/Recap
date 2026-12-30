import Foundation

/// Survives Core ML crashing the app while it loads an on-device model.
///
/// Some iOS builds crash inside Core ML itself while compiling a model for the phone's chip
/// (seen on iOS 27.0: a null dereference in the Neural Engine compiler as Parakeet
/// loaded). That crash can't be caught, and because a downloaded model loads
/// again on the next launch, the app crashed on every open.
///
/// So each load leaves a marker on disk first and clears it after, whether the load worked or
/// threw. A marker still there on a later read means that load took the app down, and the model
/// moves one step down its ladder (a safer setting, then off). Every model's steps start over when
/// iOS changes, since an update may fix the bug, and when the model is removed in Settings.
final class ModelLoadGuard: @unchecked Sendable {
    static let shared = ModelLoadGuard(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("model-load-guard.json"))

    /// Thrown instead of loading a model that crashed the app on every step.
    struct Disabled: LocalizedError {
        let key: String
        var errorDescription: String? { "This model crashed while loading on this version of iOS, so it is turned off." }
    }

    private struct State: Codable, Equatable {
        var system: String
        var steps: [String: Int] = [:]
        var loading: [String] = []
    }

    private let file: URL
    private let system: String
    private let lock = NSLock()
    /// Whether the last run ended in a crash, when the crash reporter knows (nil: unknown). A
    /// marker left by a run that was only killed (out of memory, or ended by iOS while suspended
    /// in the background) is then not counted, so a normal kill never slows a working phone.
    /// Set once at launch, before any model loads.
    var lastRunCrashed: () -> Bool? = { nil }

    init(file: URL, system: String = ProcessInfo.processInfo.operatingSystemVersionString) {
        self.file = file; self.system = system
    }

    /// How many steps down `key` has moved: 0 is the normal load. Settles any load that never
    /// finished (it crashed the app) before answering.
    func step(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return settled().steps[key] ?? 0
    }

    /// Runs `load` at the model's current step. Past the last step, throws `Disabled` without
    /// loading. `steps` is how many ways there are to load it (1: on, then off).
    func load<T>(_ key: String, steps: Int, _ load: (Int) async throws -> T) async throws -> T {
        let step = try begin(key, steps: steps)
        defer { end(key) }
        return try await load(step)
    }

    /// Forgets that `key` ever crashed, e.g. when its files are removed and downloaded again.
    func reset(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        var state = settled()
        state.steps[key] = nil
        save(state)
    }

    private func begin(_ key: String, steps: Int) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        var state = settled()
        let step = state.steps[key] ?? 0
        guard step < steps else { throw Disabled(key: key) }
        state.loading.append(key); inFlight.append(key)
        save(state)
        return step
    }

    private func end(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        var state = read()
        if let index = state.loading.firstIndex(of: key) { state.loading.remove(at: index) }
        if let index = inFlight.firstIndex(of: key) { inFlight.remove(at: index) }
        save(state)
    }

    /// Loads running in this process right now. Their markers are not crashes.
    private var inFlight: [String] = []
    /// The state with crashed loads counted: every marker on disk that no load of this process
    /// owns was left by a load that died with the app. Callers hold the lock.
    private func settled() -> State {
        var state = read()
        var crashed = state.loading
        for key in inFlight { if let index = crashed.firstIndex(of: key) { crashed.remove(at: index) } }
        guard !crashed.isEmpty else { return state }
        if lastRunCrashed() != false { for key in Set(crashed) { state.steps[key, default: 0] += 1 } }
        state.loading = inFlight
        save(state)
        return state
    }

    private func read() -> State {
        guard let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(State.self, from: data),
              state.system == system else { return State(system: system) }
        return state
    }

    private func save(_ state: State) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
        } catch {
            // Without the file the guard can't count crashes, but loading must still go ahead.
        }
    }
}
