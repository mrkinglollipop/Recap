import Foundation
import LocalAuthentication

/// Device owner authentication (Face ID, Touch ID or the passcode). Tests supply a fake.
protocol DeviceOwnerAuthenticating {
    /// True only when the device owner authenticated just now. Any error, cancel or unavailability is false.
    func authenticateDeviceOwner(reason: String) async -> Bool
}

/// `LAContext` with policy `.deviceOwnerAuthentication`. A fresh context per call, so an earlier success is
/// never reused (`touchIDAuthenticationAllowableReuseDuration` stays 0).
struct LAContextDeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
    func authenticateDeviceOwner(reason: String) async -> Bool {
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}

/// Settings > Recovery code > Show. The master key is not read from the Keychain until authentication succeeds,
/// and nothing of the code is returned otherwise.
struct RecoveryCodeRedisplay {
    enum Outcome {
        case shown(RecoveryCode)
        case notAuthenticated
        /// The Keychain holds no master key, so there is no code to show.
        case noKey
    }

    let keyStore: any ArchiveKeyStoring
    let authenticator: any DeviceOwnerAuthenticating

    func reveal(reason: String) async throws -> Outcome {
        guard await authenticator.authenticateDeviceOwner(reason: reason), !Task.isCancelled else {
            return .notAuthenticated
        }
        guard let keyData = try keyStore.readMasterKey() else { return .noKey }
        return .shown(try RecoveryCode(masterKey: keyData))
    }
}
