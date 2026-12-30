import Foundation
import Combine
import UIKit

enum FirmwareUpdateState: Equatable {
    case idle, checking, upToDate(String), available(String), legacyWarning(String)
    case downloading(Double), savingAudio, preparing, uploading(Double), finishing, verifying
    case done(String), cancelled, failed(String)
    var busy: Bool {
        switch self {
        case .checking, .downloading, .savingAudio, .preparing, .uploading, .finishing, .verifying: return true
        default: return false
        }
    }
    var canCancel: Bool { switch self { case .downloading, .uploading: return true; default: return false } }
}

@MainActor final class FirmwareUpdater: ObservableObject {
    @Published private(set) var state: FirmwareUpdateState = .idle
    @Published private(set) var installed: String?
    @Published private(set) var needsPairing = false
    private let source: FirmwareProviding
    private let installer: FirmwareInstalling
    private let capture: FirmwareCapture
    private let defaults: UserDefaults
    private let now: () -> Date
    private let awake: @MainActor (Bool) -> Void
    private var task: Task<Void, Never>?
    private var release: FirmwareRelease?
    private var checkedPendant: FirmwarePendant?
    private var pending: Pending?
    private var repairRequested = false
    private var failedCheck: (pendant: FirmwarePendant, date: Date)?
    private struct Pending: Codable {
        let device: UUID; let original: FirmwareVersion; let target: FirmwareVersion
        var pendant: FirmwarePendant { FirmwarePendant(id: device, version: original) }
    }
    private struct CheckCache: Codable {
        let device: UUID; let installed: FirmwareVersion; let date: Date; let release: FirmwareRelease?
    }
    init(source: FirmwareProviding, installer: FirmwareInstalling, capture: FirmwareCapture,
         defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         awake: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }) {
        self.source = source; self.installer = installer; self.capture = capture; self.defaults = defaults; self.now = now; self.awake = awake
        if let data = defaults.data(forKey: "firmware.pending") { pending = try? JSONDecoder().decode(Pending.self, from: data) }
    }
    var busy: Bool { state.busy }
    var rowDetail: String {
        if let pending { return "Confirm update: \(pending.target)" }
        if let release { return "Update available: \(release.version)" }
        if case .upToDate = state { return "Up to date" }
        return installed ?? "Check for updates"
    }
    /// Called while the pendant sheet is open. Cache is scoped to the exact device and installed version.
    func check(force: Bool = false) {
        guard !busy else { return }
        if !force {
            switch state {
            case .idle, .upToDate, .available, .done: break
            case .failed:
                // An unconfirmed update is checked again once the pendant reports the target image.
                if let pending, let current = try? capture.pendant(), current.id == pending.device, current.version == pending.target { break }
                guard let failedCheck, let current = try? capture.pendant() else { return }
                let elapsed = now().timeIntervalSince(failedCheck.date)
                guard current != failedCheck.pendant || elapsed >= 86400 || elapsed < 0 else { return }
            default: return
            }
        }
        if pending != nil { verifyAgain(); return }
        let pendant: FirmwarePendant
        do { pendant = try capture.pendant() }
        catch { if force { state = .failed(Self.message(error)) }; return }
        installed = pendant.version.description
        if !force, let data = defaults.data(forKey: "firmware.check"),
           let cache = try? JSONDecoder().decode(CheckCache.self, from: data),
           cache.device == pendant.id, cache.installed == pendant.version,
           now().timeIntervalSince(cache.date) >= 0, now().timeIntervalSince(cache.date) < 86400 {
            release = cache.release; checkedPendant = pendant
            state = cache.release.map { .available($0.version.description) } ?? .upToDate(pendant.version.description)
            return
        }
        state = .checking; needsPairing = false; release = nil; checkedPendant = nil; failedCheck = nil
        task = Task { [self] in
            do {
                let found = try await source.latest(installed: pendant.version)
                guard try capture.pendant() == pendant else { throw FirmwareProblem.disconnected }
                release = found; checkedPendant = pendant
                let cache = CheckCache(device: pendant.id, installed: pendant.version, date: now(), release: found)
                defaults.set(try JSONEncoder().encode(cache), forKey: "firmware.check")
                state = found.map { .available($0.version.description) } ?? .upToDate(pendant.version.description)
            } catch { failedCheck = (pendant, now()); state = .failed(Self.message(error)) }
            task = nil
        }
    }
    func update(acceptLegacyAudioLoss: Bool = false) {
        guard !busy, pending == nil, let release, let checkedPendant else { return }
        do {
            guard try capture.pendant() == checkedPendant else { throw FirmwareProblem.disconnected }
            // Below 3.0.20 Recap has no ring protocol to drain the pendant (OmiValues.supportsRing), so it can't
            // know whether audio is stored. The owner saves it with the Omi app, then explicitly accepts the risk.
            if checkedPendant.version < FirmwareVersion("3.0.20")!, !acceptLegacyAudioLoss {
                state = .legacyWarning(release.version.description); return
            }
        } catch { state = .failed(Self.message(error)); return }
        state = .preparing; needsPairing = false
        task = Task { [self] in
            var held = false
            var lightPrepared = false
            var finishing = false
            do {
                try await capture.checkBattery()
                state = .downloading(0)
                let file = try await source.download(release) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(progress)
                    }
                }
                try Task.checkCancellation()
                guard try capture.pendant() == checkedPendant else { throw FirmwareProblem.disconnected }
                // Refresh after download, before the final empty-ring reply and immediate link release.
                try await capture.checkBattery()
                if checkedPendant.version >= FirmwareVersion("3.0.20")! {
                    state = .savingAudio
                    try await capture.saveStoredAudio()
                }
                guard try capture.pendant() == checkedPendant else { throw FirmwareProblem.disconnected }
                state = .preparing
                lightPrepared = true
                guard await capture.prepareForFirmwareUpdate() else { throw FirmwareProblem.releaseLink }
                try Task.checkCancellation()
                guard try capture.pendant() == checkedPendant else { throw FirmwareProblem.disconnected }
                held = true
                try await capture.releaseConnection()
                let pending = Pending(device: checkedPendant.id, original: checkedPendant.version, target: release.version)
                self.pending = pending
                defaults.set(try JSONEncoder().encode(pending), forKey: "firmware.pending")
                awake(true)
                try await installer.install(file: file, device: checkedPendant.id) { [weak self] event in
                    guard let self else { return }
                    switch event {
                    case .preparing: self.state = .preparing
                    case .uploading(let progress): self.state = .uploading(progress)
                    case .finishing: self.state = .finishing
                    case .resetting: finishing = true; self.state = .finishing
                    }
                }
                finishing = true; state = .verifying
                try await capture.confirm(checkedPendant, target: release.version)
                complete(version: release.version)
            } catch is CancellationError {
                // Cancellation is offered only before confirmation/reset; the old image is still active.
                clearPending(); state = .cancelled
            } catch {
                if !finishing || (error as? FirmwareProblem) == .notInstalled { clearPending() }
                state = .failed(Self.message(error)); needsPairing = pending != nil && (error as? FirmwareProblem) == .confirmation
            }
            // Storage sync stays on even when the update is unconfirmed: the session picks the ring protocol from a
            // fresh firmware read on every connection, and custody firmware saves audio only through the ring.
            if held { capture.resumeCapture(allowStorage: true) }
            if lightPrepared { capture.firmwareUpdateFinished() }
            awake(false); task = nil
        }
    }
    func cancel() {
        switch state {
        case .downloading: task?.cancel()
        case .uploading: installer.cancelUpload()
        default: break
        }
    }
    func retry() {
        if pending != nil { verifyAgain() }
        else if release != nil { update() }
        else { check(force: true) }
    }
    func pairAgain(_ action: () -> Void) {
        guard !busy, pending != nil else { return }
        repairRequested = true
        action() // The existing AccessorySetupKit flow is the owner's choice of pendant.
    }
    private func verifyAgain() {
        guard !busy, var pending else { return }
        if repairRequested {
            do {
                let selected = try capture.pendant()
                pending = Pending(device: selected.id, original: pending.original, target: pending.target)
                self.pending = pending
                defaults.set(try JSONEncoder().encode(pending), forKey: "firmware.pending")
                repairRequested = false
            } catch { state = .failed(Self.message(error)); return }
        }
        state = .verifying; needsPairing = false; awake(true)
        task = Task { [self] in
            do { try await capture.confirm(pending.pendant, target: pending.target); complete(version: pending.target) }
            catch {
                if (error as? FirmwareProblem) == .notInstalled { clearPending() }
                state = .failed(Self.message(error)); needsPairing = self.pending != nil
            }
            capture.resumeCapture(allowStorage: true)
            awake(false); task = nil
        }
    }
    private func complete(version: FirmwareVersion) {
        clearPending(); defaults.removeObject(forKey: "firmware.check")
        installed = version.description; release = nil; state = .done(version.description)
    }
    private func clearPending() { pending = nil; repairRequested = false; defaults.removeObject(forKey: "firmware.pending") }
    private static func message(_ error: Error) -> String { (error as? FirmwareProblem)?.errorDescription ?? FirmwareProblem.install.errorDescription! }
}

@MainActor enum FirmwareRuntime {
    static let shared = FirmwareUpdater(source: FirmwareCatalog(), installer: NordicFirmwareTransport(),
                                        capture: SessionFirmwareCapture(session: CaptureRuntime.shared.session))
}
