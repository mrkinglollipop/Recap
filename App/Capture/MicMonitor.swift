import Foundation
import Combine

enum MicGain: Int, CaseIterable, Identifiable {
    case plus10 = 6, plus15 = 7, plus20 = 8
    var id: Int { rawValue }
    var decibels: Int { (rawValue - 4) * 5 }
    var label: String { "+\(decibels) dB" }
    static let preference = "capture.micGain"
    static func preferred(_ defaults: UserDefaults) -> MicGain {
        MicGain(rawValue: defaults.integer(forKey: preference)) ?? .plus15
    }
}

enum PendantLight: String, CaseIterable, Identifiable {
    case normal, dimWhileRecording, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .normal: return "Normal"
        case .dimWhileRecording: return "Dim while recording"
        case .off: return "Off"
        }
    }
    static let preference = "capture.pendantLight"
    static let normalRatio: UInt8 = 50
    // Linear PWM for every color. 10% is provisional until optical hardware acceptance.
    static let dimRatio: UInt8 = 10
    static func preferred(_ defaults: UserDefaults) -> Self {
        defaults.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .normal
    }
}

/// Shared serialized one-byte write/read-back/reapply path for gain and pendant light.
/// A changed target waits for the previous response, so a late Dim ACK cannot confirm Normal.
final class PendantSettingWriter {
    enum Event { case applying(UInt8), checking(UInt8), confirmed(UInt8), reported(UInt8), invalid, failed(String, reading: Bool) }
    private let transport: CaptureTransport
    private let characteristic: UUID
    private let changed: (Event) -> Void
    private var available = false
    private var writing = false, reading = false, reapply = false
    private var waitedSeconds = 0
    private var target: UInt8, written: UInt8
    init(transport: CaptureTransport, characteristic: UUID, initialValue: UInt8, changed: @escaping (Event) -> Void) {
        self.transport = transport; self.characteristic = characteristic; self.changed = changed
        target = initialValue; written = initialValue
    }
    func configure() { guard !available else { return }; available = true; apply() }
    func reset() { available = false; writing = false; reading = false; reapply = false; waitedSeconds = 0 }
    func set(_ value: UInt8, force: Bool = false) {
        guard value != target || force else { return }
        target = value; apply()
    }
    private func apply() {
        guard available else { return }
        if writing || reading { reapply = true; return }
        reapply = false; written = target; writing = true; waitedSeconds = 0
        changed(.applying(written)); transport.write(Data([written]), to: characteristic)
    }
    func didWrite() {
        guard writing else { return }
        writing = false; reading = true; waitedSeconds = 0; changed(.checking(written)); transport.read(characteristic)
    }
    /// Call once a second. CoreBluetooth drops a request it will not run without any callback;
    /// a request that never answers must not swallow every later change for the rest of the connection.
    func tick(timeout: Int = 5) {
        guard writing || reading else { waitedSeconds = 0; return }
        waitedSeconds += 1
        if waitedSeconds >= timeout { failed("No response from pendant") }
    }
    func didRead(_ data: Data, valid: (UInt8) -> Bool) {
        guard reading else { return }
        reading = false
        // Publish only after scheduling the latest target, never confirm an obsolete response.
        if reapply || written != target { apply(); return }
        if data.count == 1, valid(data.byte(0)) {
            changed(data.byte(0) == written ? .confirmed(written) : .reported(data.byte(0)))
        } else { changed(.invalid) }
    }
    func failed(_ detail: String) {
        let wasReading = reading
        writing = false; reading = false
        if reapply || written != target { apply(); return }
        changed(.failed(detail, reading: wasReading))
    }
}

/// Counts actual decoded live samples before any normalization. PLC and historical replay are excluded.
struct MicClippingCounter {
    static let nearFullScale = 32_440 // 99% of signed 16-bit full scale, about -0.09 dBFS.
    static let warningSamples = 160 // 10 ms accumulated at 16 kHz in one wall-clock minute.
    private(set) var minute: UInt64?
    private(set) var count = 0
    private var warned = false
    mutating func add(_ samples: [Int16], at time: UInt64) -> Bool {
        let key = time / 60_000
        if minute != key { minute = key; count = 0; warned = false }
        count += samples.reduce(0) { $0 + (abs(Int($1)) >= Self.nearFullScale ? 1 : 0) }
        if count > Self.warningSamples && !warned { warned = true; return true }
        return false
    }
    func count(at time: UInt64) -> Int { minute == time / 60_000 ? count : 0 }
}

/// Main-queue confined, like CaptureSession. One timer per second, never one per audio packet.
final class MicMonitor: ObservableObject {
    /// Clipping is a diagnostic, not an audio consumer. Decoding every 20 ms pendant frame here
    /// duplicated the transcription decoder all day. Sample at most once a second instead.
    static let clippingSampleInterval: UInt64 = 1_000
    static func shouldSampleClipping(previous: UInt64?, now: UInt64) -> Bool {
        previous.map { now < $0 || now - $0 >= clippingSampleInterval } ?? true
    }
    @Published private(set) var asleepSince: UInt64?
    @Published private(set) var gain: MicGain
    @Published private(set) var gainStatus = "Applies when connected"
    @Published private(set) var error: String?
    private let persistence: CapturePersistence
    private let scheduler: CaptureScheduler
    private let defaults: UserDefaults
    private let transport: CaptureTransport
    private var lastArrival: UInt64?
    private var generation = 0
    private var active = false
    private lazy var gainWriter = PendantSettingWriter(transport: transport, characteristic: OmiGATT.micGain, initialValue: UInt8(gain.rawValue)) { [weak self] event in
        guard let self else { return }
        func label(_ value: UInt8) -> String { MicGain(rawValue: Int(value))?.label ?? self.gain.label }
        switch event {
        case .applying(let value): self.gainStatus = "Applying \(label(value))"
        case .checking(let value): self.gainStatus = "Written \(label(value)), checking"
        case .confirmed(let value): self.gainStatus = "Confirmed \(label(value))"
        case .reported(let value): self.gainStatus = "Pendant reports \(label(value))"
        case .invalid: self.gainStatus = "Written, read-back invalid"
        case .failed(let detail, let reading):
            self.gainStatus = reading ? "Written \(self.gain.label), read-back unavailable" : "Gain write failed: \(detail)"
        }
    }
    private var open: MicSleepSpan?
    private var unsaved: [String: MicSleepSpan] = [:]
    /// Versions handed to `writeQueue` and not yet answered. Keeps a slow write from piling up copies of itself.
    private var inFlight: [String: MicSleepSpan] = [:]
    /// Serial queue for sleep-span writes. The database has one writer; waiting for it on the main thread froze the
    /// app for a second. Serial keeps writes in the order they were made. nil writes inline (tests).
    private let writeQueue: DispatchQueue?
    private var decoder: OpusDecoder?
    private var previous: CapturedFrame?
    private var lastDecodedAt: UInt64?
    private(set) var clipping = MicClippingCounter()

    init(persistence: CapturePersistence, scheduler: CaptureScheduler, preferences: UserDefaults, transport: CaptureTransport,
         writeQueue: DispatchQueue? = nil) {
        self.persistence = persistence; self.scheduler = scheduler; defaults = preferences; self.transport = transport
        self.writeQueue = writeQueue
        gain = MicGain.preferred(preferences)
    }
    func begin() {
        guard !active else { return }
        active = true; lastArrival = scheduler.now; generation += 1
        tick(generation)
    }
    func packet() {
        if !active { begin() } // Restored, already-subscribed peripherals can deliver before discovery.
        evaluate()
        close(at: scheduler.now)
        lastArrival = scheduler.now
    }
    /// Battery saver turned live audio off: silence no longer says anything about the mic. Close any open sleep
    /// span and stop judging until live audio returns (`begin()` or `packet()`). The gain setting is untouched.
    func suspend() {
        close(at: scheduler.now)
        active = false; generation += 1; lastArrival = nil
    }
    func stop() {
        close(at: scheduler.now)
        active = false; generation += 1; lastArrival = nil
        gainWriter.reset()
        gainStatus = "Applies when connected"; decoder = nil; previous = nil; lastDecodedAt = nil
    }
    private func tick(_ token: Int, after delay: TimeInterval = 1) {
        scheduler.after(delay) { [weak self] in
            guard let self, self.active, self.generation == token else { return }
            self.evaluate(); self.flush(); self.objectWillChange.send()
            // Follow the most recent packet's deadline without scheduling a task for every packet.
            let elapsed = self.lastArrival.map { self.scheduler.now >= $0 ? self.scheduler.now - $0 : 0 } ?? 0
            let next = self.open != nil ? 1 : Double(1_001 - min(1_000, elapsed)) / 1_000
            self.tick(token, after: next)
        }
    }
    private func evaluate() {
        guard active, let lastArrival, scheduler.now > lastArrival, scheduler.now - lastArrival > 1_000 else { return }
        if open == nil {
            let start = lastArrival + 1_000
            open = MicSleepSpan(id: UUID().uuidString, start: start, observedUntil: scheduler.now)
            asleepSince = start
        }
        if var span = open {
            span.observedUntil = max(span.observedUntil, scheduler.now)
            open = span; unsaved[span.id] = span
        }
    }
    private func close(at time: UInt64) {
        if var span = open {
            span.end = max(span.observedUntil, time); span.observedUntil = span.end!
            unsaved[span.id] = span; open = nil; asleepSince = nil
        }
        flush()
    }
    private func flush() {
        guard let writeQueue else {
            var failure: String?
            for (id, span) in unsaved {
                do { try persistence.saveMicSleep(span); unsaved.removeValue(forKey: id) }
                catch { failure = "Mic sleep could not be saved: \(error.localizedDescription)" }
            }
            if error != failure { error = failure }
            return
        }
        let persistence = persistence
        // Oldest first, so a span's later version is always written after its earlier one.
        for (id, span) in unsaved.sorted(by: { $0.value.start < $1.value.start }) where inFlight[id] != span {
            inFlight[id] = span
            writeQueue.async { [weak self] in
                var failure: String?
                do { try persistence.saveMicSleep(span) }
                catch { failure = "Mic sleep could not be saved: \(error.localizedDescription)" }
                DispatchQueue.main.async { self?.written(span, failure: failure) }
            }
        }
    }
    /// Main queue. Drops the span from `unsaved` only if no newer version has been recorded meanwhile; a failed
    /// write stays in `unsaved` and is tried again on the next flush.
    private func written(_ span: MicSleepSpan, failure: String?) {
        if inFlight[span.id] == span { inFlight[span.id] = nil }
        if failure == nil, unsaved[span.id] == span { unsaved[span.id] = nil }
        let current = failure ?? (unsaved.isEmpty ? nil : error)
        if error != current { error = current }
    }
    func today(at time: UInt64) -> (count: Int, seconds: Double) {
        let date = Date(timeIntervalSince1970: Double(time) / 1000)
        let start = UInt64(max(0, Calendar.current.startOfDay(for: date).timeIntervalSince1970 * 1000))
        do {
            var spans = Dictionary(uniqueKeysWithValues: try persistence.micSleeps(from: start, to: time + 1).map { ($0.id, $0) })
            for (id, span) in unsaved { spans[id] = span }
            if var open { open.observedUntil = max(open.observedUntil, time); spans[open.id] = open }
            let relevant = spans.values.filter { $0.start <= time && ($0.end ?? $0.observedUntil) > start }
            return (relevant.count, Double(relevant.reduce(UInt64(0)) { $0 + $1.milliseconds(from: start, to: time) }) / 1000)
        } catch { return (0, 0) }
    }
    func configureGain(available: Bool) {
        guard available else { return }
        gainWriter.set(UInt8(gain.rawValue)); gainWriter.configure()
    }
    func selectGain(_ value: MicGain) {
        gain = value; defaults.set(value.rawValue, forKey: MicGain.preference); applyGain()
    }
    /// Also called when a firmware revision arrives: updates can reset device settings.
    func applyGain() { gainWriter.set(UInt8(gain.rawValue), force: true) }
    func gainWritten() { gainWriter.didWrite() }
    func gainRead(_ data: Data) { gainWriter.didRead(data) { MicGain(rawValue: Int($0)) != nil } }
    func gainFailed(_ detail: String) { gainWriter.failed(detail) }
    func decoded(_ samples: [Int16], at time: UInt64) throws {
        if clipping.add(samples, at: time) {
            persistence.recordDiagnostic(CaptureEvent(unixMilliseconds: time, kind: "mic_clipping",
                detail: "Clipping: \(clipping.count) near-full-scale samples this minute; mic gain \(gain.label)", appState: "capture")) { _ in }
        }
    }
    func decode(_ frame: CapturedFrame) {
        guard Self.shouldSampleClipping(previous: lastDecodedAt, now: frame.arrivalUnixMilliseconds) else { return }
        do {
            if let previous, previous.streamID != frame.streamID || previous.lastPacketID &+ 1 != frame.packetID ||
                frame.arrivalUnixMilliseconds > previous.arrivalUnixMilliseconds + 1_000 { decoder = nil }
            if decoder == nil { decoder = try OpusDecoder() }
            let samples = try decoder!.decode(frame.opus)
            self.previous = frame
            lastDecodedAt = frame.arrivalUnixMilliseconds
            try decoded(samples, at: frame.arrivalUnixMilliseconds)
        } catch { decoder = nil } // Audio remains preserved; transcription owns its own decode-error reporting.
    }
}
