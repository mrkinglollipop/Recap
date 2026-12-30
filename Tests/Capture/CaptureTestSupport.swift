import Foundation
@testable import Recap

/// Shared by CaptureSessionTests and CapturePauseTests. Moved unchanged apart from access level.
final class ScriptedTransport: CaptureTransport {
    var onEvent: ((CaptureTransportEvent) -> Void)?
    var commands: [String] = []
    var writes: [(UUID, Data)] = []
    var onWrite: ((Data, UUID) -> Void)?
    var identifiers: [String] = []
    private var announced: Set<UUID> = []
    private var disconnectIntent = CaptureDisconnectIntent()
    func start(restorationIdentifier: String) { identifiers.append(restorationIdentifier) }
    func connect(_ identifier: UUID) { disconnectIntent.beginConnection(); commands.append("connect") }
    func connect(_ identifier: UUID, after delay: TimeInterval) { disconnectIntent.beginConnection(); commands.append("connect after \(Int(delay))") }
    func disconnect() { disconnectIntent.requestDisconnect(); commands.append("disconnect") }
    func scan() { commands.append("scan") }
    func stopScan() { commands.append("stopScan") }
    func discoverPrimary() { commands.append("primary") }
    func discoverOptional() { commands.append("optional") }
    func read(_ characteristic: UUID) { commands.append("read:\(characteristic)") }
    func write(_ data: Data, to characteristic: UUID) { guard announced.contains(characteristic) else { return }; commands.append("write:\(characteristic)"); writes.append((characteristic, data)); onWrite?(data, characteristic) }
    func subscribe(_ characteristic: UUID) { guard announced.contains(characteristic) else { return }; commands.append("subscribe:\(characteristic)") }
    func unsubscribe(_ characteristic: UUID) { guard announced.contains(characteristic) else { return }; commands.append("unsubscribe:\(characteristic)") }
    func linkEnded(error: Error? = nil) {
        emit(.disconnected(error?.localizedDescription ?? "Disconnected", requested: disconnectIntent.didDisconnect(error: error)))
    }
    func emit(_ event: CaptureTransportEvent) {
        switch event {
        case .connected, .restored(_, connected: true, connecting: _): disconnectIntent.connectionEstablished()
        case .characteristics(let chars, _), .restoredCharacteristics(let chars): announced.formUnion(chars)
        case .disconnected, .failed, .power(false): announced.removeAll()
        default: break
        }
        onEvent?(event)
    }
}
final class ManualScheduler: CaptureScheduler {
    var now: UInt64 = 1_800_000_000_000
    var tasks: [(UInt64, () -> Void)] = []
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) { tasks.append((now + UInt64(seconds * 1000), action)) }
    func advance(_ milliseconds: UInt64) {
        let target = now + milliseconds
        while let next = tasks.enumerated().filter({ $0.element.0 <= target }).min(by: { $0.element.0 < $1.element.0 }) {
            let task = tasks.remove(at: next.offset); now = task.0; task.1()
        }
        now = target
    }
}
final class MemoryPersistence: CapturePersistence {
    var boundaries: [UInt64] = []
    func newConversation(at milliseconds: UInt64) throws { boundaries.append(milliseconds) }
    var micSpans: [String: MicSleepSpan] = [:]
    var failMicSave = false
    func saveMicSleep(_ span: MicSleepSpan) throws {
        if failMicSave { throw WireError.invalidValue }
        micSpans[span.id] = span
    }
    func micSleeps(from lower: UInt64, to upper: UInt64) throws -> [MicSleepSpan] {
        micSpans.values.filter { $0.start < upper && ($0.end ?? $0.observedUntil) > lower }
    }
    var live: [CapturedFrame] = [], ring: [CapturedFrame] = []
    var events: [CaptureEvent] = [], bookmarks: [UInt64] = []
    var cursors: [UUID: UInt64] = [:]
    var operations: [String] = []
    var failFlush = false, failCursor = false, failLive = false, failRingAppend = false, failPrepare = false
    var failLiveFlush = false, livePrepares = 0
    var dropped: [UUID: UInt64] = [:]
    func prepareLive() throws { livePrepares += 1; if failLive { throw WireError.invalidValue } }
    var liveFlushes = 0
    func flushLive() throws { liveFlushes += 1; if failLive || failLiveFlush { throw WireError.invalidValue } }
    func prepareRing(byteCount: Int) throws { if failPrepare || failRingAppend || failFlush { throw WireError.invalidValue } }
    func droppedCount(for device: UUID) throws -> UInt64? { dropped[device] }
    func saveDroppedCount(_ count: UInt64, for device: UUID) throws { dropped[device] = count }
    func appendLive(_ frame: CapturedFrame) throws { if failLive { throw WireError.invalidValue }; live.append(frame) }
    func appendRing(_ frame: CapturedFrame) throws { if failRingAppend { throw WireError.invalidValue }; operations.append("append"); ring.append(frame) }
    var custodyRecords: Set<String> = []
    /// `liveFlushes` as each custody write began: a skipped live-held record needs the live copy durable first.
    var liveFlushesAtCustodyWrite: [Int] = []
    func storeCustodyRecords(_ records: [CustodyCaptureRecord], device: UUID, ringID: UInt64) throws -> [CapturedFrame] {
        liveFlushesAtCustodyWrite.append(liveFlushes)
        operations.append("custody-write")
        if failRingAppend { throw WireError.invalidValue }
        operations.append("custody-fsync")
        if failFlush { throw WireError.invalidValue }
        var inserted: [CapturedFrame] = []
        for record in records {
            if custodyRecords.insert("\(device):\(ringID):\(record.sequence)").inserted { inserted += record.frames }
        }
        ring += inserted; return inserted
    }
    func flushRing() throws { operations.append("flush"); if failFlush { throw WireError.invalidValue } }
    /// Ordinary backlog updates keep the earliest start and leave a rest's transfer clock alone.
    var backlogFirstSeen: UInt64?
    func setPendantBacklog(firstSeen: UInt64?) throws {
        guard restUntil == nil else { return }
        if let firstSeen { if backlogFirstSeen == nil { backlogFirstSeen = firstSeen } } else { backlogFirstSeen = nil }
    }
    /// `pendant_backlog.tail_from`: each settled read replaces it.
    var tailFrom: UInt64?
    private var restUntil: UInt64?
    func updatePendantTail(_ update: PendantTailUpdate) throws {
        switch update {
        case .resetLink:
            if restUntil == nil { tailFrom = nil }
        case .beganRest(let at):
            if restUntil == nil {
                tailFrom = at; backlogFirstSeen = nil; restUntil = at + UInt64(ConversationBuilder.pendantRestMaximum)
            }
        case .connected(let at):
            if let tailFrom, restUntil == tailFrom + UInt64(ConversationBuilder.pendantRestMaximum) {
                let start = backlogFirstSeen ?? at
                restUntil = start + UInt64(ConversationBuilder.pendantBacklogMaximum); backlogFirstSeen = start
            }
        case .dropped(let at):
            if let restUntil, restUntil <= at { tailFrom = nil; self.restUntil = nil; backlogFirstSeen = nil }
            try setPendantBacklog(firstSeen: at)
        case .settled(let from):
            tailFrom = from; restUntil = nil; backlogFirstSeen = nil
        case .forgotPendant:
            if restUntil != nil { tailFrom = nil; restUntil = nil; backlogFirstSeen = nil }
        }
    }
    func cursor(for device: UUID) throws -> UInt64? { cursors[device] }
    func saveCursor(_ cursor: UInt64, for device: UUID) throws {
        operations.append("cursor:\(cursor)"); if failCursor { throw WireError.invalidValue }; cursors[device] = cursor
    }
    func saveRingCheckpoint(cursor: UInt64, dropped: UInt64?, for device: UUID) throws {
        try saveCursor(cursor, for: device)
        if let dropped { self.dropped[device] = dropped }
    }
    func record(_ event: CaptureEvent) throws { events.append(event) }
    var bookmarkLabels: [String] = []
    func bookmark(at milliseconds: UInt64, label: String) throws { bookmarks.append(milliseconds); bookmarkLabels.append(label) }
}
