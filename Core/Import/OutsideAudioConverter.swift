import Foundation

/// Local Cancel keeps completed frames (R150); feed delivery requires the whole source.
final class ImportControl: @unchecked Sendable {
    let keepsCancelledProgress: Bool
    init(keepsCancelledProgress: Bool = true) { self.keepsCancelledProgress = keepsCancelledProgress }
    private let lock = NSLock()
    private var cancelled = false
    private var placed = false
    private var keepingProgress = false
    func cancel() { lock.lock(); defer { lock.unlock() }; cancelled = true }
    func check() throws { lock.lock(); defer { lock.unlock() }; if cancelled && !placed && !keepingProgress { throw OutsideImportError.cancelled } }
    func rename(_ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled && !keepingProgress { throw OutsideImportError.cancelled }
        try body(); placed = true
    }
    var wasCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func keepProgress() { lock.lock(); defer { lock.unlock() }; keepingProgress = true }
    var finishing: Bool { lock.lock(); defer { lock.unlock() }; return placed }
}

final class OutsideAudioConverter {
    struct Output { let files: [URL]; let frames: Int; var durationMilliseconds: Int64 { Int64(frames) * 20 } }
    /// Thermal polling is injected so a 90 s wall-clock pause costs no suite time.
    static func convert(directory: URL, start: Int64, control: ImportControl, streamID: UInt64 = UInt64.random(in: 1...UInt64.max),
                        thermal: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
                        pause: @escaping () -> Void = { Thread.sleep(forTimeInterval: 0.25) },
                        progress: @escaping (Int64) -> Void = { _ in },
                        stream: (@escaping ([Int16]) throws -> Void) throws -> Void) throws -> Output {
        var count = 0, clock = Date(timeIntervalSince1970: Double(start) / 1000)
        let clockLock = NSLock()
        let writer = try CaptureStore(directory: directory, now: { clockLock.lock(); defer { clockLock.unlock() }; return clock })
        defer { try? writer.close() }
        let encoder = try OpusFrameEncoder()
        var tail: [Int16] = []; tail.reserveCapacity(320)
        var paused = false
        func write(_ pcm: [Int16]) throws {
            try control.check()
            if thermal() == .serious || thermal() == .critical { paused = true }
            while paused {
                try control.check()
                let state = thermal()
                if state == .nominal || state == .fair { paused = false } else { pause() }
            }
            if count % 30_000 == 0 { try encoder.reset() }
            clockLock.lock(); clock = Date(timeIntervalSince1970: Double(start + Int64(count) * 20) / 1000); clockLock.unlock()
            try writer.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start + Int64(count) * 20),
                packetID: UInt16(truncatingIfNeeded: count), streamID: streamID, source: .ring, opus: encoder.encode(pcm)))
            count += 1
            if count % 500 == 0 { progress(Int64(count) * 20) }
        }
        do {
            try stream { block in
                for sample in block {
                    tail.append(sample)
                    if tail.count == 320 { try write(tail); tail.removeAll(keepingCapacity: true) }
                }
            }
            guard count > 0 || !tail.isEmpty else { throw OutsideImportError.empty }
            if !tail.isEmpty { tail += Array(repeating: 0, count: 320 - tail.count); try write(tail) }
            try write(Array(repeating: 0, count: 320)) // encoder lookahead flush, walls deliberately unshifted
        } catch OutsideImportError.cancelled where count > 0 && control.keepsCancelledProgress {
            // The writer closes below. Keep every complete frame, without continuing the source decode.
        }
        control.keepProgress()
        try writer.close(); progress(Int64(count) * 20)
        return Output(files: writer.segmentURLs(), frames: count)
    }
}
