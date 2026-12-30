import Foundation
import iOSMcuManagerLibrary

enum FirmwareTransferEvent: Equatable {
    case preparing, uploading(Double), finishing, resetting
}
@MainActor protocol FirmwareInstalling: AnyObject {
    func install(file: URL, device: UUID, event: @escaping (FirmwareTransferEvent) -> Void) async throws
    func cancelUpload()
}

/// Nordic delivers on its queue; forward every delegate mutation to the main actor.
@MainActor final class NordicFirmwareTransport: NSObject, FirmwareInstalling, FirmwareUpgradeDelegate {
    private var transport: McuMgrBleTransport?
    private var manager: FirmwareUpgradeManager?
    private var continuation: CheckedContinuation<Void, Error>?
    private var event: ((FirmwareTransferEvent) -> Void)?
    private var uploading = false
    private var progress = FirmwareUploadProgress(sizes: [])
    static var configuration: FirmwareUpgradeConfiguration {
        FirmwareUpgradeConfiguration(estimatedSwapTime: 0, eraseAppSettings: true, pipelineDepth: 1, upgradeMode: .confirmOnly)
    }
    func install(file: URL, device: UUID, event: @escaping (FirmwareTransferEvent) -> Void) async throws {
        let package = try McuMgrPackage(from: file)
        progress = FirmwareUploadProgress(sizes: package.images.map { $0.data.count })
        let transport = McuMgrBleTransport(device)
        self.transport = transport; self.event = event
        let manager = FirmwareUpgradeManager(transport: transport, delegate: self); self.manager = manager
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            manager.start(package: package, using: Self.configuration)
        }
    }
    func cancelUpload() { if uploading { uploading = false; manager?.cancel() } }
    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil; uploading = false
        transport?.close(); manager = nil; transport = nil; event = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
    static func event(for state: FirmwareUpgradeState) -> FirmwareTransferEvent? {
        switch state {
        case .upload: return .uploading(0)
        case .eraseAppSettings, .test, .confirm: return .finishing
        case .reset: return .resetting
        default: return nil
        }
    }
    nonisolated func upgradeDidStart(controller: FirmwareUpgradeController) {
        Task { @MainActor in self.event?(.preparing) }
    }
    nonisolated func upgradeStateDidChange(from previousState: FirmwareUpgradeState, to newState: FirmwareUpgradeState) {
        Task { @MainActor in
            self.uploading = newState == .upload
            if let event = Self.event(for: newState) { self.event?(event) }
            if newState == .cancelled { self.finish(CancellationError()) }
        }
    }
    nonisolated func upgradeDidComplete() { Task { @MainActor in self.finish(nil) } }
    nonisolated func upgradeDidFail(inState state: FirmwareUpgradeState, with error: Error) {
        Task { @MainActor in self.finish(FirmwareProblem.install) }
    }
    nonisolated func upgradeDidCancel(state: FirmwareUpgradeState) { Task { @MainActor in self.finish(CancellationError()) } }
    nonisolated func uploadProgressDidChange(bytesSent: Int, imageSize: Int, timestamp: Date) {
        Task { @MainActor in
            guard self.uploading else { return }
            self.event?(.uploading(self.progress.record(bytes: bytesSent, imageSize: imageSize)))
        }
    }
}

/// Nordic reports each core separately. Weight by package bytes so the second core does not restart at 0%.
struct FirmwareUploadProgress {
    let sizes: [Int]
    private var index = 0
    private var previousBytes = 0
    init(sizes: [Int]) { self.sizes = sizes }
    mutating func record(bytes: Int, imageSize: Int) -> Double {
        guard !sizes.isEmpty, imageSize > 0 else { return 0 }
        if bytes < previousBytes, previousBytes >= sizes[index], index + 1 < sizes.count { index += 1 }
        // Validation may skip a core already present in the secondary slot on a retried upload.
        if sizes[index] != imageSize, let match = sizes.indices.first(where: { $0 >= index && sizes[$0] == imageSize }) { index = match }
        previousBytes = max(0, min(bytes, imageSize))
        let total = sizes.reduce(0, +)
        guard total > 0 else { return 0 }
        return min(1, Double(sizes.prefix(index).reduce(0, +) + previousBytes) / Double(total))
    }
}
