import SwiftUI
import Network
import GRDB

/// Mounted only through K1's capability-gated account coordinator.
@MainActor final class ArchiveRuntime: ObservableObject {
    @Published private(set) var status = StoreStatus.keyUnavailable
    @Published private(set) var protectedThrough: Int64?
    @Published private(set) var notices: [ArchiveAccountEvent] = []
    @Published private(set) var recodeNeeded = false
    @Published private(set) var backingUp = false
    @Published private(set) var lastSnapshot: Int64?
    @Published private(set) var snapshotSize: Int64 = 0
    @Published private(set) var serverUsage: Int64 = 0
    /// The last Back Up Now outcome on this launch; nil until the button is used.
    @Published private(set) var lastResult: ManualBackupResult?
    let queue: ArchiveUploadQueue
    let linode: LinodeArchiveBackend
    private let monitor = NWPathMonitor()
    private var consumers: [Task<Void, Never>] = []
    let http: ArchiveBackgroundHTTP
    init(database: RecapDatabase, root: URL, sessions: @escaping () throws -> AccountSession?,
         identity: @escaping () throws -> ArchiveUploadIdentity?, sessionEnded: @escaping (AccountSession) -> Void) throws {
        let http = ArchiveBackgroundHTTP(); self.http = http
        http.activate()
        let linode = LinodeArchiveBackend(http: http, session: sessions)
        self.linode = linode
        queue = try ArchiveUploadQueue(database: database, root: root, router: ArchiveRouter(backends: [.linode: linode]),
            linode: linode, keyTransport: RecapAccountTransport(), currentSession: sessions, identity: identity)
        queue.sessionEnded = sessionEnded
        queue.changed = { [weak self] in self?.refresh() }
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied, wifi = !path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in
                self?.queue.policy.connected = connected; self?.queue.policy.wifi = wifi; self?.queue.policy.constrained = constrained
            }
        }
        monitor.start(queue: DispatchQueue(label: "recap.archive.path"))
        consumers.append(Task { [weak self, events = linode.events] in
            for await event in events {
                guard !Task.isCancelled, let self else { return }
                self.queue.receive(event); await self.queue.tick()
            }
        })
        http.finishedEvents = { [weak self] in
            Task { @MainActor in
                await self?.queue.drainBackgroundEvents()
                ArchiveBackgroundHandoff.finish()
            }
        }
        refresh()
    }
    deinit { monitor.cancel(); consumers.forEach { $0.cancel() } }
    func tick() async {
        UIDevice.current.isBatteryMonitoringEnabled = true
        queue.policy.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        queue.policy.batteryLow = UIDevice.current.batteryLevel >= 0 && UIDevice.current.batteryLevel < 0.2
        queue.policy.pluggedIn = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        await queue.tick()
        let due: Int64?
        do { due = try queue.read { try Int64.fetchOne($0, sql: "SELECT snapshot_due_at FROM profile WHERE id=1") } }
        catch {
            BackgroundRetryDiagnostics.record("snapshot_deadline", error, dataErrorsOnly: false)
            due = nil
        }
        SnapshotBackground.submit(due: due)
    }
    func backUpNow() async {
        guard !backingUp else { return }; backingUp = true; lastResult = nil
        defer { backingUp = false }
        // Stay busy until the server confirms the snapshot or refuses it; the upload runs in the background session.
        let result = await queue.manualBackup()
        refresh(); lastResult = result
    }
    private func refresh() {
        status = queue.progress.status; protectedThrough = try? queue.protectedThrough(); notices = queue.progress.notices
        recodeNeeded = ((try? queue.read { try Int64.fetchOne($0, sql: "SELECT recode_prompt_at FROM profile WHERE id=1") }) ?? nil) != nil
        lastSnapshot = queue.snapshots.lastVerified; snapshotSize = queue.snapshots.lastSize; serverUsage = queue.snapshots.usage
    }
    var statusText: String { Self.text(status: status) }
    static func text(status: StoreStatus) -> String {
        switch status {
        case .ready: return "Backing up to Recap’s server"
        case .signedOut: return "Recap is signed out on this iPhone. Sign in to keep backing up."
        case .notWriter: return "Recap moved to another iPhone"
        case .verificationFailed: return "Couldn’t verify a backup. Your history is still on this iPhone."
        case .proofRequired: return "Confirm your Apple Account to resume backups"
        case .full: return "Recap’s server is full"
        case .unreachable: return "Can’t reach Recap’s server"
        case .keyUnavailable: return "Finish setting up to back up your history"
        default: return "Backups are paused"
        }
    }
}

struct ArchiveStatusContent: View {
    let status: StoreStatus
    let protectedThrough: Int64?
    /// A verified snapshot already holds every owner action up to its time.
    var lastSnapshot: Int64? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ArchiveRuntime.text(status: status)).fixedSize(horizontal: false, vertical: true)
            if let protectedThrough {
                Text("Protected through \(Date(timeIntervalSince1970: Double(protectedThrough) / 1000).formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote).foregroundStyle(.recapQuiet)
            } else if lastSnapshot == nil { Text("No owner actions backed up yet").font(.footnote).foregroundStyle(.recapQuiet) }
        }.accessibilityElement(children: .combine)
    }
}
struct ArchiveStatusRow: View {
    @ObservedObject var archive: ArchiveRuntime
    @ObservedObject var account: AccountCoordinator
    @State private var claimError: String?
    var body: some View {
        ArchiveStatusContent(status: archive.status, protectedThrough: archive.protectedThrough, lastSnapshot: archive.lastSnapshot)
        SnapshotBackupControls(lastSnapshot: archive.lastSnapshot, size: archive.snapshotSize, usage: archive.serverUsage,
                               backingUp: archive.backingUp, enabled: account.session != nil, result: archive.lastResult) { Task { await archive.backUpNow() } }
        if archive.status == .notWriter {
            Button("Use this iPhone for Recap") { Task { await account.claimArchiveWriter(); await archive.tick() } }
                .controlSize(.large).disabled(account.busy)
        }
        if archive.status == .proofRequired {
            Button("Confirm your Apple Account") { Task { await account.claimArchiveWriter(); await archive.tick() } }
                .controlSize(.large).disabled(account.busy)
        }
        if archive.recodeNeeded { Text("Make a new recovery code").foregroundStyle(.orange) }
        ForEach(archive.notices) { event in
            Text(Self.notice(event)).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
        if !archive.notices.isEmpty {
            Button("Dismiss account notices") { Task {
                do { try await archive.queue.acknowledgeNotices() }
                catch { claimError = "Couldn’t dismiss the notices. Try again when connected." }
            } }.controlSize(.large)
        }
        if let claimError { Text(claimError).foregroundStyle(.recapQuiet) }
    }
    static func notice(_ event: ArchiveAccountEvent) -> String {
        let kind: String
        switch event.kind {
        case "writer-claimed": kind = "Recap moved to another iPhone"
        case "session-started": kind = "An iPhone signed in"
        case "session-ended": kind = "An iPhone signed out"
        case "passkey-added": kind = "A passkey was added"
        case "passkey-removed": kind = "A passkey was removed"
        case "deletion-requested": kind = "Account deletion requested"
        case "deletion-cancelled": kind = "Account deletion cancelled"
        default: kind = "Your Recap account changed"
        }
        return kind + " · " + Date(timeIntervalSince1970: Double(event.at) / 1000).formatted(date: .abbreviated, time: .shortened) + (event.deviceLabel.isEmpty ? "" : " · " + event.deviceLabel)
    }
}

struct SnapshotStatusContent: View {
    let lastSnapshot: Int64?
    let size: Int64
    let usage: Int64
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let lastSnapshot {
                Text("Last snapshot \(Date(timeIntervalSince1970: Double(lastSnapshot) / 1000).formatted(date: .abbreviated, time: .shortened))")
            } else { Text("No snapshot backed up yet") }
            if size > 0 { Text("Snapshot size: \(ByteCountFormatter.string(fromByteCount: size, countStyle: .binary))").font(.footnote).foregroundStyle(.recapQuiet) }
            if usage >= SnapshotBackup.budget * 4 / 5 {
                Text("Your server backup is using at least 80% of its 20 GB budget. Older monthly snapshots are removed first.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let lastSnapshot, Int64(Date().timeIntervalSince1970 * 1000) - lastSnapshot > SnapshotBackup.day {
                Text("Last snapshot is over a day old. Back up now.").font(.footnote)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

struct SnapshotBackupControls: View {
    let lastSnapshot: Int64?
    let size: Int64
    let usage: Int64
    var backingUp = false
    var enabled = true
    var result: ManualBackupResult? = nil
    let backUp: () -> Void
    var body: some View {
        SnapshotStatusContent(lastSnapshot: lastSnapshot, size: size, usage: usage)
        Button(action: backUp) { ManualBackupButtonLabel(title: "Back up now", busyTitle: "Backing up…", backingUp: backingUp) }
            .controlSize(.large).disabled(backingUp || !enabled)
        if let result, !backingUp { ManualBackupResultText(result: result) }
    }
}

struct ManualBackupButtonLabel: View {
    let title: String
    let busyTitle: String
    let backingUp: Bool
    var body: some View {
        if backingUp {
            HStack(spacing: 8) { ProgressView(); Text(busyTitle) }.accessibilityElement(children: .combine)
        } else { Text(title) }
    }
}

struct ManualBackupResultText: View {
    let result: ManualBackupResult
    static func text(_ result: ManualBackupResult) -> String {
        if case .succeeded(let at) = result { return "Backed up " + AccountBackupState.date(at) }
        return result.message
    }
    var body: some View {
        let failed: Bool = { if case .failed = result { return true }; return false }()
        Text(Self.text(result)).font(.footnote).foregroundStyle(failed ? Color.red : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The system's completion is released only after delegate events have been reconciled locally.
@MainActor enum ArchiveBackgroundHandoff {
    static var completion: (() -> Void)?
    static func finish() { let callback = completion; completion = nil; callback?() }
}
final class ArchiveAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard AccountConfiguration.enabled, identifier == ArchiveBackgroundHTTP.identifier,
              let runtime = AccountCoordinator.shared?.archive else { completionHandler(); return }
        ArchiveBackgroundHandoff.completion = completionHandler
        Task { @MainActor in await runtime.tick() }
    }
}
