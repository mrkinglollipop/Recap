import Foundation

/// CV1 firmware 32c68e6, transport.c, storage.c, button.c, haptic.c;
/// full accelerometer UUID cross-checked against app/lib/services/devices/models.dart.
enum OmiGATT {
    private static func audio(_ suffix: String) -> UUID { UUID(uuidString: "19B1\(suffix)-E8F2-537E-4F6C-D104768A1214")! }
    static let audioService = audio("0000")
    static let audioData = audio("0001")
    static let codec = audio("0002")
    static let audioSpeaker = audio("0003") // CV1 disabled
    static let settingsService = audio("0010")
    static let ledDimRatio = audio("0011")
    static let micGain = audio("0012")
    static let chargingStatus = audio("0013")
    /// Firmware 3.0.24+: persistent capture mute (1 = muted). Fails closed on a settings read error (settings.c).
    static let captureMute = audio("0015")
    static let featuresService = audio("0020")
    static let features = audio("0021")
    static let timeService = audio("0030")
    static let timeWrite = audio("0031")
    static let timeRead = audio("0032")
    static let diagnosticsService = audio("0040")
    static let diagnostics = audio("0041")
    static let storageService = UUID(uuidString: "30295780-4301-EABD-2904-2849ADFEAE43")!
    static let storageControl = UUID(uuidString: "30295781-4301-EABD-2904-2849ADFEAE43")!
    static let storageStatus = UUID(uuidString: "30295782-4301-EABD-2904-2849ADFEAE43")!
    static let buttonService = UUID(uuidString: "23BA7924-0000-1000-7450-346EAC492E92")!
    static let button = UUID(uuidString: "23BA7925-0000-1000-7450-346EAC492E92")!
    static let hapticService = UUID(uuidString: "CAB1AB95-2EA5-4F4D-BB56-874B72CFC984")!
    static let haptic = UUID(uuidString: "CAB1AB96-2EA5-4F4D-BB56-874B72CFC984")!
    static let accelerometerService = UUID(uuidString: "32403790-0000-1000-7450-BF445E5829A2")!
    static let accelerometer = UUID(uuidString: "32403791-0000-1000-7450-BF445E5829A2")!
    static let batteryService = UUID(uuidString: "0000180F-0000-1000-8000-00805F9B34FB")!
    static let battery = UUID(uuidString: "00002A19-0000-1000-8000-00805F9B34FB")!
    static let deviceInfoService = UUID(uuidString: "0000180A-0000-1000-8000-00805F9B34FB")!
    static let model = UUID(uuidString: "00002A24-0000-1000-8000-00805F9B34FB")!
    static let serial = UUID(uuidString: "00002A25-0000-1000-8000-00805F9B34FB")!
    static let firmware = UUID(uuidString: "00002A26-0000-1000-8000-00805F9B34FB")!
    static let hardware = UUID(uuidString: "00002A27-0000-1000-8000-00805F9B34FB")!
    static let manufacturer = UUID(uuidString: "00002A29-0000-1000-8000-00805F9B34FB")!
    static let smpService = UUID(uuidString: "8D53DC1D-1DB7-4CD3-868B-8A527460AA84")!
    static let cv1Codec: UInt8 = 21
}

enum OmiValues {
    static func timeSync(epochSeconds: UInt32) -> Data {
        var data = Data(); data.appendInteger(epochSeconds); return data
    }
    static func deviceTime(_ data: Data) throws -> UInt32 {
        guard data.count == 4 else { throw WireError.invalidLength }; return try data.integer(at: 0)
    }
    /// 8 bytes through 3.0.24; Omi's next build appends a 4-byte packet marker to a double tap (12 bytes).
    static func button(_ data: Data) throws -> Int32 {
        guard data.count >= 8 else { throw WireError.invalidLength }; return try data.integer(at: 0)
    }
    /// Capture mute: one byte, 0 recording, anything else muted.
    static func captureMuted(_ data: Data) throws -> Bool {
        guard data.count == 1 else { throw WireError.invalidLength }; return data.byte(0) != 0
    }
    static func battery(_ data: Data) throws -> UInt8 {
        guard data.count == 1 else { throw WireError.invalidLength }
        guard data.byte(0) <= 100 else { throw WireError.invalidValue }; return data.byte(0)
    }
    /// Only strict numeric semantic versions are accepted; ambiguous strings fail closed.
    static func supportsRing(firmware: String) -> Bool {
        let parts = firmware.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              let major = UInt(parts[0]), let minor = UInt(parts[1]), let patch = UInt(parts[2]) else { return false }
        return major > 3 || (major == 3 && (minor > 0 || patch >= 20))
    }
}
