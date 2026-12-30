import Foundation

struct FirmwarePendant: Equatable {
    let id: UUID
    let version: FirmwareVersion
}

@MainActor protocol FirmwareCapture: AnyObject {
    func pendant() throws -> FirmwarePendant
    func checkBattery() async throws
    func saveStoredAudio() async throws
    func prepareForFirmwareUpdate() async -> Bool
    func firmwareUpdateFinished()
    func releaseConnection() async throws
    func confirm(_ pendant: FirmwarePendant, target: FirmwareVersion) async throws
    func resumeCapture(allowStorage: Bool)
}

/// Polls main-queue session facts, never display strings. Session owns all BLE and ring ingestion.
@MainActor final class SessionFirmwareCapture: FirmwareCapture {
    let session: CaptureSession?
    private let now: () -> Date
    private let sleep: () async throws -> Void
    init(session: CaptureSession?, now: @escaping () -> Date = Date.init,
         sleep: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) }) {
        self.session = session; self.now = now; self.sleep = sleep
    }
    func pendant() throws -> FirmwarePendant {
        guard let session, session.connected, let id = session.device else { throw FirmwareProblem.disconnected }
        guard session.model == "Omi CV 1" else { throw FirmwareProblem.unsupportedDevice }
        guard let version = session.firmware.flatMap(FirmwareVersion.init) else { throw FirmwareProblem.unknownVersion }
        return FirmwarePendant(id: id, version: version)
    }
    private func wait(seconds: TimeInterval, problem: FirmwareProblem, until ready: () -> Bool) async throws {
        let deadline = now().addingTimeInterval(seconds)
        while !ready() {
            try Task.checkCancellation()
            guard now() < deadline else { throw problem }
            try await sleep()
        }
    }
    func checkBattery() async throws {
        guard let session, session.connected else { throw FirmwareProblem.disconnected }
        session.holdRestForFirmware()
        let revision = session.firmwareBatteryRevision, chargingRevision = session.firmwareChargingRevision
        session.refreshFirmwareBattery()
        func eligible() -> Bool {
            (session.firmwareChargingRevision > chargingRevision && session.charging == true) ||
                (session.firmwareBatteryRevision > revision && (session.battery.map { $0 >= 30 } ?? false))
        }
        try await wait(seconds: 10, problem: .battery) { eligible() || !session.connected }
        guard session.connected, eligible() else { throw FirmwareProblem.battery }
    }
    func saveStoredAudio() async throws {
        guard let session, session.connected else { throw FirmwareProblem.disconnected }
        session.holdRestForFirmware()
        guard session.firmwareStorageReady else { throw FirmwareProblem.storage }
        // Pre-3.0.20 images expose the characteristic but cannot run Recap's legacy
        // INFO/READ/ADVANCE protocol. Refuse the update rather than wait or flash
        // while their unread ring may still contain audio.
        guard session.firmware.map(OmiValues.supportsRing) != false else { throw FirmwareProblem.storage }
        let revision = session.firmwareEmptyRevision, failure = session.firmwareSyncFailureRevision, id = session.device
        session.syncNow()
        try await wait(seconds: 900, problem: .storage) {
            session.firmwareEmptyRevision > revision || session.firmwareSyncFailureRevision > failure || !session.connected || session.device != id
        }
        guard session.connected, session.device == id, session.firmwareSyncFailureRevision == failure,
              session.firmwareEmptyRevision > revision else { throw FirmwareProblem.storage }
    }
    func prepareForFirmwareUpdate() async -> Bool {
        guard let session else { return false }
        return await withCheckedContinuation { continuation in
            session.prepareForFirmwareUpdate { continuation.resume(returning: $0) }
        }
    }
    func firmwareUpdateFinished() { session?.firmwareUpdateFinished() }
    func releaseConnection() async throws {
        guard let session, session.connected else { throw FirmwareProblem.disconnected }
        guard session.charging == true || (session.battery.map { $0 >= 30 } ?? false) else { throw FirmwareProblem.battery }
        session.holdForFirmwareUpdate()
        try await wait(seconds: 10, problem: .releaseLink) { !session.connected && !session.connectOutstanding }
    }
    func confirm(_ pendant: FirmwarePendant, target: FirmwareVersion) async throws {
        guard let session, session.device == pendant.id else { throw FirmwareProblem.confirmation }
        let revision = session.firmwareReadRevision
        session.reconnectForFirmwareVerification()
        do {
            try await wait(seconds: 180, problem: .confirmation) {
                session.device != pendant.id || (session.connected && session.firmwareReadRevision > revision && session.firmware.flatMap(FirmwareVersion.init) == target)
            }
        } catch {
            if session.device == pendant.id, session.connected, session.firmwareReadRevision > revision,
               session.firmware.flatMap(FirmwareVersion.init) == pendant.version { throw FirmwareProblem.notInstalled }
            throw error
        }
        guard session.device == pendant.id, session.connected, session.firmwareReadRevision > revision,
              session.firmware.flatMap(FirmwareVersion.init) == target, target != pendant.version else { throw FirmwareProblem.confirmation }
    }
    func resumeCapture(allowStorage: Bool) { session?.finishFirmwareUpdate(allowStorage: allowStorage) }
}
