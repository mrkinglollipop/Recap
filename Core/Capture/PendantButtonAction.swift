import Foundation

enum PendantButtonAction: String, CaseIterable, Identifiable {
    case bookmark, pauseResume, newConversation, nothing
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bookmark: return "Bookmark"
        case .pauseResume: return "Pause / resume"
        case .newConversation: return "New conversation"
        case .nothing: return "Nothing"
        }
    }
    static let tapKey = "pendant.button.tap"
    static let doubleKey = "pendant.button.double"
    static func preferred(event: Int32, settings: AccountSettings) -> Self {
        let key = event == 2 ? doubleKey : tapKey
        return settings.string(forKey: key).flatMap(Self.init(rawValue:)) ?? (event == 2 ? .pauseResume : .bookmark)
    }
}

/// Both firmware event styles are supported: double alone, or tap followed by double.
/// The research notes do not document a double window; use the specified 300 ms fallback.
final class PendantButtonDispatcher {
    private let scheduler: CaptureScheduler
    private var generation = 0
    init(scheduler: CaptureScheduler) { self.scheduler = scheduler }
    func cancel() { generation += 1 }
    func receive(_ event: Int32, action: PendantButtonAction,
                 perform: @escaping (PendantButtonAction, UInt64) -> Void) {
        guard event == 1 || event == 2 else { return }
        cancel()
        let token = generation, pressedAt = scheduler.now
        if event == 2 { perform(action, pressedAt); return }
        scheduler.after(0.3) { [weak self] in
            guard self?.generation == token else { return }
            perform(action, pressedAt)
        }
    }
}
