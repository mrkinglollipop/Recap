import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// DIAG1: Send diagnostics. Claude asks through the Recap connector (request_diagnostics); this iPhone, when its own
/// switch is on, uploads the same copy Share a Copy of My Data makes (voice data stripped, no audio) to the owner's
/// Recap server, where only this account's connector can read it, for 72 hours.
///
/// iOS decides when Recap runs: the server's silent push, a background refresh, launch and opening Recap all call
/// `wake()`. Work done in the background is held with background time and resumes where the server says it stopped,
/// so a large copy may finish only once Recap is opened. The switch's footer shows when a copy was last sent.
@MainActor final class ClaudeDiagnostics: ObservableObject {
    static let shared = ClaudeDiagnostics()
    static let enabledKey = "diagnostics.claudeMayRequest"
    static let lastSentKey = "diagnostics.lastSentAt"
    /// The account configured by RECAP_OWNER_ACCOUNT_ID (Config/Owner.xcconfig) has diagnostics on by default.
    /// For other accounts, diagnostics are off until enabled.

    @Published private(set) var progress: String?
    @Published private(set) var lastSent: Date?
    private let settings: AccountSettings
    private let http: any AccountHTTPTransport
    private var baseURL: URL { pinnedBaseURL ?? AccountConfiguration.serverURL }  // read per request: the server can be chosen after this was made
    private let pinnedBaseURL: URL?
    private var running: Task<Void, Never>?
    private var reported: (account: String, enabled: Bool)?
    private var forgetObserver: NSObjectProtocol?
    static let withdrawKey = "diagnostics.withdrawAfterForget"
    static let forgetHandledKey = "diagnostics.forgetHandledAt"

    init(settings: AccountSettings = .standard, http: any AccountHTTPTransport = AccountURLSession(timeout: 120),
         baseURL: URL? = nil) {
        self.settings = settings; self.http = http; self.pinnedBaseURL = baseURL
        lastSent = Self.date(settings.string(forKey: Self.lastSentKey))
        if Self.tourFixture { lastSent = lastSent ?? Date().addingTimeInterval(-2 * 60 * 60) }
        forgetObserver = NotificationCenter.default.addObserver(forName: ProcessingForget.didCommit, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in await self?.forgotten() }
        }
    }

    /// Review #715 M4: a copy made before a Forget still holds the forgotten words. On any Forget (including one
    /// finished at launch, read back from `ProcessingForget.lastCommitted`), the local copy is deleted, and with the
    /// switch on any request or finished copy on the server is withdrawn, the same withdrawal as turning the switch
    /// off. The switch is then reported again, so Claude can ask for a fresh copy.
    func forgotten() async {
        running?.cancel(); progress = nil
        await wake()
    }
    private func catchUpOnForget(account: String?) {
        let last = ProcessingForget.lastCommitted(settings)
        guard last > (settings.string(forKey: Self.forgetHandledKey).flatMap { Int64($0) } ?? 0) else { return }
        Self.removeCopies(except: nil)
        if isEnabled(account: account) { settings.set(true, forKey: Self.withdrawKey); reported = nil }
        settings.set(String(last), forKey: Self.forgetHandledKey)
    }

    /// The screen tour shows the section without an account, switched on and sent two hours ago.
    static var tourFixture: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-RecapTourDiagnostics")
        #else
        return false
        #endif
    }

    private var session: AccountSession? { AccountConfiguration.enabled ? AccountCoordinator.shared?.ordinarySession : nil }

    func isEnabled(account: String?) -> Bool {
        if let stored = settings.object(forKey: Self.enabledKey) as? NSNumber { return stored.boolValue }
        return (account != nil && account == RecapIdentity.ownerAccountID) || Self.tourFixture
    }

    var enabled: Bool { isEnabled(account: session?.accountID) }

    func setEnabled(_ value: Bool) {
        settings.set(value, forKey: Self.enabledKey)
        objectWillChange.send()
        if !value {
            // Withdrawn: stop sending and delete the local copy now, not on the next request.
            running?.cancel(); progress = nil
            Self.removeCopies(except: nil)
        }
        reported = nil
        Task { await wake() }
    }

    /// Tell the server this phone's switch (so a request with it off is refused at once), then send any copy Claude
    /// asked for. Never waits for an upload: that runs on its own, under background time.
    func wake() async {
        catchUpOnForget(account: session?.accountID)
        guard let session else { return }
        if settings.bool(forKey: Self.withdrawKey) {
            // Kept until the server confirms, so an offline Forget still withdraws the server's copy later.
            do {
                _ = try await send("PUT", "v1/diagnostics/consent", json: ["enabled": false], session: session)
                settings.removeObject(forKey: Self.withdrawKey)
                reported = (session.accountID, false)
            } catch { return }
        }
        let on = isEnabled(account: session.accountID)
        if reported?.account != session.accountID || reported?.enabled != on {
            do {
                _ = try await send("PUT", "v1/diagnostics/consent", json: ["enabled": on], session: session)
                reported = (session.accountID, on)
            } catch { return }  // Signed out, not the writer, or offline: try again on the next wake.
        }
        guard on else { Self.removeCopies(except: nil); return }
        guard running == nil else { return }
        running = Task { [weak self] in
            await self?.sendRequested(session)
            self?.running = nil
        }
    }

    // MARK: Upload

    private struct Pending: Decodable {
        let id: Int64
        let sha256: String?
        let next_index: Int
        let chunk_bytes: Int
        let max_bytes: Int
    }
    private struct PendingReply: Decodable { let request: Pending? }
    private struct Started: Decodable { let next_index: Int; let chunk_bytes: Int }
    private struct Stored: Decodable { let next_index: Int; let state: String }

    private func sendRequested(_ session: AccountSession) async {
        HeatActivity.mark("diagnostics_check", started: true)
        defer { HeatActivity.mark("diagnostics_check", started: false) }
        let hold = Hold()
        hold.id = UIApplication.shared.beginBackgroundTask(withName: "Send diagnostics") { [weak self] in
            MainActor.assumeIsolated {
                self?.running?.cancel()
                hold.release()
            }
        }
        defer { hold.release(); progress = nil }
        do {
            let data = try await send("GET", "v1/diagnostics/request", session: session)
            guard let pending = try JSONDecoder().decode(PendingReply.self, from: data).request else {
                Self.removeCopies(except: nil); return
            }
            guard isEnabled(account: session.accountID) else {
                Self.removeCopies(except: nil)
                _ = try await send("POST", "v1/diagnostics/requests/\(pending.id)/decline",
                                   json: ["reason": "Turned off on the iPhone"], session: session)
                return
            }
            Self.removeCopies(except: pending.id)
            progress = "Preparing a copy for Claude…"
            let mark = ProcessingForget.lastCommitted(settings)
            let copy = try await Self.prepare(pending.id)
            // A Forget while the copy was made: throw it away; the next wake withdraws and starts again.
            guard ProcessingForget.lastCommitted(settings) == mark else { Self.removeCopies(except: nil); return }
            guard copy.bytes <= pending.max_bytes else {
                _ = try await send("POST", "v1/diagnostics/requests/\(pending.id)/decline",
                                   json: ["reason": "The copy is larger than the server accepts"], session: session)
                Self.removeCopies(except: nil)
                return
            }
            let startReply = try await send("POST", "v1/diagnostics/requests/\(pending.id)/start",
                                            json: ["bytes": copy.bytes, "sha256": copy.sha256], session: session)
            let started = try JSONDecoder().decode(Started.self, from: startReply)
            let count = (copy.bytes + started.chunk_bytes - 1) / started.chunk_bytes
            var index = started.next_index
            let handle = try FileHandle(forReadingFrom: copy.url)
            defer { try? handle.close() }
            while index < count {
                try Task.checkCancellation()
                guard isEnabled(account: session.accountID) else { throw CancellationError() }
                progress = "Sending to Claude… \(index * 100 / max(count, 1))%"
                try handle.seek(toOffset: UInt64(index) * UInt64(started.chunk_bytes))
                let slice = try handle.read(upToCount: started.chunk_bytes) ?? Data()
                let body = try HeatActivity.measure("diagnostics_compress") { try (slice as NSData).compressed(using: .zlib) as Data }
                let reply = try await send("PUT", "v1/diagnostics/requests/\(pending.id)/chunks/\(index)",
                                           body: body, contentType: "application/octet-stream", session: session)
                let stored = try JSONDecoder().decode(Stored.self, from: reply)
                if stored.state == "ready" { break }
                index = stored.next_index
            }
            let now = Date()
            settings.set(String(Int64(now.timeIntervalSince1970 * 1000)), forKey: Self.lastSentKey)
            lastSent = now
            Self.removeCopies(except: nil)
        } catch {
            // Cancelled, suspended, offline or refused: the server keeps the request and where it stopped.
        }
    }

    /// Background time, handed back once (on expiry or when the upload ends).
    @MainActor private final class Hold {
        var id = UIBackgroundTaskIdentifier.invalid
        func release() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    private struct Copy { let url: URL; let bytes: Int; let sha256: String }

    nonisolated private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClaudeDiagnostics", isDirectory: true)
    }

    /// One copy per request, kept until it is sent, so a resumed upload sends the same bytes the server expects.
    nonisolated private static func prepare(_ id: Int64) async throws -> Copy {
        try await Task.detached(priority: .utility) { () throws -> Copy in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("diagnostics_copy", cost) }
            let manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let url = folder.appendingPathComponent("\(id).sqlite")
            if !manager.fileExists(atPath: url.path) {
                let export = try ShareDataExportModel.makeLive()
                defer { export.remove() }
                try manager.moveItem(at: export.url, to: url)
            }
            var hasher = SHA256()
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var bytes = 0
            while let block = try handle.read(upToCount: 1 << 20), !block.isEmpty {
                hasher.update(data: block); bytes += block.count
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return Copy(url: url, bytes: bytes, sha256: digest)
        }.value
    }

    nonisolated private static func removeCopies(except id: Int64?) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name != id.map({ "\($0).sqlite" }) {
            try? manager.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: Wire

    private enum Failure: Error { case response(Int) }

    private func send(_ method: String, _ path: String, json: [String: Any]? = nil, body: Data? = nil,
                      contentType: String = "application/json", session: AccountSession) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        if let json { request.httpBody = try JSONSerialization.data(withJSONObject: json) } else { request.httpBody = body }
        request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.response(status) }
        return data
    }

    private static func date(_ milliseconds: String?) -> Date? {
        guard let milliseconds, let value = Double(milliseconds) else { return nil }
        return Date(timeIntervalSince1970: value / 1000)
    }
}

/// Settings › Privacy & Data: the switch, and when a copy last went to Claude.
struct ClaudeDiagnosticsSection: View {
    @ObservedObject var diagnostics: ClaudeDiagnostics = .shared

    var body: some View {
        Section {
            Toggle("Let Claude Request Diagnostics", isOn: Binding(
                get: { diagnostics.enabled }, set: { diagnostics.setEnabled($0) }))
                .accessibilityIdentifier("privacy.claudeDiagnostics")
            if let progress = diagnostics.progress {
                HStack { ProgressView(); Text(progress).foregroundStyle(.secondary) }
                    .accessibilityElement(children: .combine)
            }
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = "When Claude asks through your Recap connector, this iPhone sends the same copy as Share a Copy of "
            + "My Data to your Recap server, for Claude to read. Deleted after 3 days."
        if let sent = diagnostics.lastSent {
            text += " Last sent " + sent.formatted(.relative(presentation: .named)) + "."
        }
        return text
    }
}
