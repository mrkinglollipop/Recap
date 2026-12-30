import SwiftUI

@MainActor final class RemindersHandoffModel: ObservableObject {
    @Published private(set) var states: [String: String] = [:]
    /// Follow-ups tied to a reminder the owner already had (shown as "In Reminders").
    @Published private(set) var linked: Set<String> = []
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    private var handoff: RemindersHandoff?
    private var task: Task<Void, Never>?
    private var refreshes = 0
    init(handoff: RemindersHandoff? = nil) { self.handoff = handoff }
    /// Called from the summary's `.task`, so the read waits off the main thread and is cancelled with the view.
    func configure(database: RecapDatabase?) async {
        if handoff == nil, let database { handoff = RemindersHandoff(database: database, phone: EventKitPhoneActionStore()) }
        await refresh()
    }
    func canSend(_ uid: String) -> Bool { !busy && (states[uid] == nil || states[uid] == "failed") }
    /// Never a synchronous read: on the main actor that waits for a free database reader.
    func refresh() async {
        guard let handoff else { return }
        // Reads can overlap (the summary's load and a send's); only the newest one may publish.
        refreshes += 1
        let generation = refreshes
        do {
            let snapshot = try await handoff.snapshot()
            guard generation == refreshes else { return }
            states = snapshot.states; linked = snapshot.linked
        } catch is CancellationError {
        } catch { if generation == refreshes { message = "Couldn’t load Reminders status." } }
    }
    func send(_ uids: [String], listID: String) {
        guard !busy, !listID.isEmpty else { return }
        guard let handoff else { message = "Couldn’t open this recap."; return }
        busy = true; message = nil
        task = Task {
            var sent = 0, failed = 0, uncertain = 0, linkedNow = 0
            for uid in uids {
                if Task.isCancelled { break }
                do {
                    let outcome = try await handoff.send(itemUID: uid, listID: listID)
                    if outcome == .sent { sent += 1 }
                    if outcome == .uncertain { uncertain += 1 }
                    if outcome == .linked { linkedNow += 1 }
                } catch is CancellationError { break }
                catch { failed += 1; message = error.localizedDescription }
                await refresh()
                await Task.yield()
            }
            // A separate task, so the closing read still runs after Cancel.
            await Task { await self.refresh() }.value
            if Task.isCancelled { message = "Cancelled. \(sent) sent to Reminders." }
            else if uncertain > 0 { message = "Check Reminders before sending again." }
            else if failed == 0 { message = sent == 0 ? (linkedNow > 0 ? "Already in Reminders." : "Already sent to Reminders.") : "Sent to Reminders." }
            else if sent > 0 { message = "\(sent) sent. \(failed) couldn’t be sent." }
            busy = false; task = nil
        }
    }
    func cancel() { task?.cancel() }
}
