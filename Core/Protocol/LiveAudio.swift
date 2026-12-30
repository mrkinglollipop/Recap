import Foundation

struct LiveNotification: Equatable {
    let id: UInt16
    let fragmentIndex: UInt8
    let opus: Data
    init(_ data: Data) throws {
        guard data.count > 3 else { throw WireError.invalidLength }
        id = try data.integer(at: 0); fragmentIndex = data.byte(2); opus = Data(data.dropFirst(3))
    }
}
struct AssembledFrame: Equatable {
    let firstNotificationID: UInt16
    let lastNotificationID: UInt16
    let opus: Data
}
struct AssemblyResult {
    var frames: [AssembledFrame] = []
    var missingNotifications: UInt16 = 0
    var discardedPartialFrame = false
    var rejectedFragment = false
}

/// Firmware transport.c:1100-1140 increments id per NOTIFICATION, idx per frame fragment.
/// There is no final-fragment flag. Emission waits for the next idx=0. Call finishCleanly()
/// at a quiet boundary. Disconnect preserves only a held single-notification frame.
struct FrameAssembler {
    private var previousID: UInt16?
    private var firstID: UInt16?
    private var lastIndex: UInt8?
    private var bytes = Data()
    private let maxFrameBytes = 1_275
    mutating func append(_ packet: LiveNotification) -> AssemblyResult {
        var result = AssemblyResult()
        if let previousID, packet.id != previousID &+ 1 {
            let distance = packet.id &- previousID
            // Old/duplicate IDs are rejected without moving the expected sequence.
            if distance == 0 || distance > 32_768 { result.rejectedFragment = true; return result }
            result.missingNotifications = distance &- 1
            if lastIndex == 0, let firstID {
                result.frames.append(AssembledFrame(firstNotificationID: firstID, lastNotificationID: previousID, opus: bytes))
            } else { result.discardedPartialFrame = firstID != nil }
            clearFrame()
        }
        if packet.fragmentIndex == 0 {
            if let firstID, let previousID {
                result.frames.append(AssembledFrame(firstNotificationID: firstID, lastNotificationID: previousID, opus: bytes))
            }
            clearFrame(); firstID = packet.id; lastIndex = 0; bytes = packet.opus
        } else if firstID != nil, let lastIndex, lastIndex < 255, packet.fragmentIndex == lastIndex + 1 {
            bytes.append(packet.opus); self.lastIndex = packet.fragmentIndex
        } else {
            result.discardedPartialFrame = result.discardedPartialFrame || firstID != nil
            result.rejectedFragment = true; clearFrame()
        }
        if bytes.count > maxFrameBytes {
            result.discardedPartialFrame = true; result.rejectedFragment = true; clearFrame()
        }
        previousID = packet.id
        return result
    }
    mutating func finishCleanly() -> AssembledFrame? {
        defer { clearFrame() }
        guard let firstID, let previousID else { return nil }
        return AssembledFrame(firstNotificationID: firstID, lastNotificationID: previousID, opus: bytes)
    }
    mutating func finishSingleNotification() -> AssembledFrame? {
        guard lastIndex == 0 else { clearFrame(); return nil }
        return finishCleanly()
    }
    mutating func discardPending() { clearFrame(); previousID = nil }
    private mutating func clearFrame() { firstID = nil; lastIndex = nil; bytes.removeAll(keepingCapacity: true) }
}

/// RFC 6716 §3.1: TOC configuration + frame count gives packet duration.
enum OpusTOC {
    static func duration(_ packet: Data) throws -> TimeInterval { Double(try sampleCount(packet)) / 16_000 }
    static func sampleCount(_ packet: Data, sampleRate: Int = 16_000) throws -> Int {
        guard !packet.isEmpty, sampleRate > 0 else { throw WireError.invalidLength }
        let toc = packet.byte(0), config = Int(toc >> 3)
        let microseconds: Int
        if config >= 16 { microseconds = 2_500 << (config & 3) }
        else if config >= 12 { microseconds = 10_000 << (config & 1) }
        else { microseconds = [10_000, 20_000, 40_000, 60_000][config & 3] }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard packet.count >= 2 else { throw WireError.truncated }
            count = Int(packet.byte(1) & 0x3f)
        }
        guard count > 0, microseconds * count <= 120_000 else { throw WireError.invalidValue }
        return sampleRate * microseconds * count / 1_000_000
    }
}
