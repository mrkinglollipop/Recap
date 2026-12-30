import Foundation
import CoreBluetooth

enum CaptureTransportEvent {
    case power(Bool), restored(UUID, connected: Bool, connecting: Bool = false), connected(UUID), disconnected(String, requested: Bool = false), failed(String), unavailable(String)
    case characteristics(Set<UUID>, primary: Bool), restoredCharacteristics(Set<UUID>)
    case value(UUID, Data), subscribed(UUID), written(UUID), error(String), operationError(UUID, String)
    /// Counts and values only, sent just before an unrequested `disconnected`: why the link ended and how strong it was.
    case signal(String)
}

/// The link's received signal strength over one connection, read at most every 30 s while values arrive (no timer, no
/// extra radio traffic: the controller measures it), so a drop can say whether the pendant was at the edge of range.
struct LinkSignalLog {
    static let interval: Double = 30
    private(set) var samples: [(time: Double, rssi: Int)] = []
    private var connectedAt: Double?
    private var requestedAt: Double?
    init(connectedAt: Double? = nil) { self.connectedAt = connectedAt }
    /// False until the transport sees the link established; a drop resets it.
    var started: Bool { connectedAt != nil }
    /// True when a read is due; the caller then asks the radio.
    mutating func readDue(at now: Double) -> Bool {
        if let requestedAt, now - requestedAt < Self.interval { return false }
        requestedAt = now; return true
    }
    mutating func record(_ rssi: Int, at now: Double) {
        guard rssi < 0, rssi > -128 else { return } // 127: not available
        samples.append((now, rssi)); if samples.count > 20 { samples.removeFirst(samples.count - 20) }
    }
    func summary(error: Error?, at now: Double) -> String {
        var parts: [String] = []
        if let error = error as NSError? { parts.append("\(error.domain) \(error.code)") } else { parts.append("no error") }
        if let connectedAt { parts.append("connected \(Int((now - connectedAt).rounded())) s") }
        if let last = samples.last {
            let values = samples.map(\.rssi).sorted()
            parts.append("RSSI \(last.rssi) dBm \(Int((now - last.time).rounded())) s before, min \(values.first ?? last.rssi), median \(values[values.count / 2]) of \(values.count)")
        } else { parts.append("no RSSI read") }
        return parts.joined(separator: "; ")
    }
}

/// Main-queue confined. The session never depends on CBPeripheral or a live radio.
protocol CaptureTransport: AnyObject {
    var onEvent: ((CaptureTransportEvent) -> Void)? { get set }
    func start(restorationIdentifier: String)
    func connect(_ identifier: UUID)
    /// Battery Saver rest: a connection request the system starts only after `delay` seconds. A later `connect(_:)`
    /// replaces it with an immediate one.
    func connect(_ identifier: UUID, after delay: TimeInterval)
    func disconnect()
    func scan()
    func stopScan()
    func discoverPrimary()
    func discoverOptional()
    func read(_ characteristic: UUID)
    func write(_ data: Data, to characteristic: UUID)
    func subscribe(_ characteristic: UUID)
    /// Battery saver: stop notifications on a characteristic. No event follows; the session tracks its own request.
    func unsubscribe(_ characteristic: UUID)
}

/// Shared by the radio adapter and scripted transports; confined to the main queue.
struct CaptureDisconnectIntent {
    private var requested = false
    mutating func beginConnection() { requested = false }
    mutating func connectionEstablished() { requested = false }
    mutating func requestDisconnect() { requested = true }
    mutating func didDisconnect(error: Error?) -> Bool {
        defer { requested = false }
        return requested && error == nil
    }
}

final class BluetoothCaptureTransport: NSObject, CaptureTransport, CBCentralManagerDelegate, CBPeripheralDelegate {
    var onEvent: ((CaptureTransportEvent) -> Void)?
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [UUID: CBCharacteristic] = [:]
    private var remaining: Set<CBUUID> = []
    private var primary = true
    private var scanRequested = false
    /// The pending request was made with a start delay (Battery Saver rest), so an immediate `connect(_:)` replaces it.
    private var delayedPending = false
    /// The delayed request was cancelled to connect at once; the cancel's own disconnect callback, if any, is not a drop.
    private var swallowCancelledPending = false
    private var disconnectIntent = CaptureDisconnectIntent()
    private var signal = LinkSignalLog()
    private let primaryServices = [OmiGATT.timeService, OmiGATT.audioService, OmiGATT.deviceInfoService]
    private let optionalServices = [OmiGATT.batteryService, OmiGATT.buttonService, OmiGATT.featuresService, OmiGATT.hapticService, OmiGATT.storageService, OmiGATT.settingsService]
    var onScanSelection: ((UUID) -> Void)?
    func start(restorationIdentifier: String) {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: restorationIdentifier,
            CBCentralManagerOptionShowPowerAlertKey: true])
    }
    func connect(_ identifier: UUID) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_connect", cost, scheduleFlush: false) }
        guard central.state == .poweredOn else { return }
        disconnectIntent.beginConnection()
        guard let p = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            onEvent?(.unavailable("Paired peripheral is unavailable")); return
        }
        peripheral = p; p.delegate = self
        if p.state == .connected {
            // Already connected: CoreBluetooth sends no didConnect, so the signal log starts here.
            disconnectIntent.connectionEstablished()
            if !signal.started { signal = LinkSignalLog(connectedAt: CFAbsoluteTimeGetCurrent()) }
            onEvent?(.connected(p.identifier))
        }
        else if delayedPending {
            // Opening the app (or a late rest) connects now instead of waiting out the rest. The delayed request is
            // cancelled whatever state CoreBluetooth reports during the delay; its cancel callback (didDisconnect or
            // didFailToConnect, with the new request already pending) is swallowed, not counted as a drop or failure.
            delayedPending = false; swallowCancelledPending = true
            central.cancelPeripheralConnection(p); central.connect(p, options: nil)
        }
        else if p.state != .connecting { central.connect(p, options: nil) }
    }
    /// CBConnectPeripheralOptionStartDelayKey: the system holds the request while Recap is suspended, and the
    /// connection wakes Recap (bluetooth-central) to pull what the pendant recorded meanwhile.
    func connect(_ identifier: UUID, after delay: TimeInterval) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_connect", cost, scheduleFlush: false) }
        guard central.state == .poweredOn else { return }
        disconnectIntent.beginConnection()
        guard let p = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            onEvent?(.unavailable("Paired peripheral is unavailable")); return
        }
        peripheral = p; p.delegate = self
        guard p.state == .disconnected else { return }
        delayedPending = true
        central.connect(p, options: [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: max(0, delay))])
    }
    func disconnect() { if let peripheral { disconnectIntent.requestDisconnect(); central.cancelPeripheralConnection(peripheral) } }
    func scan() {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_scan", cost, scheduleFlush: false) }
        scanRequested = true
        guard central?.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [BluetoothUUID.coreBluetooth(OmiGATT.audioService)], options: nil)
    }
    func stopScan() { scanRequested = false; central?.stopScan() }
    func discoverPrimary() { peripheral?.discoverServices((primaryServices + optionalServices).map(BluetoothUUID.coreBluetooth)) }
    func discoverOptional() { discover(services: optionalServices, primary: false) }
    private func discover(services: [UUID], primary: Bool) {
        self.primary = primary
        let found = (peripheral?.services ?? []).filter { service in services.contains { BluetoothUUID.foundation(service.uuid) == $0 } }
        remaining = Set(found.map(\.uuid))
        if found.isEmpty { onEvent?(.characteristics(Set(characteristics.keys), primary: primary)); return }
        for service in found { peripheral?.discoverCharacteristics(nil, for: service) }
    }
    func read(_ characteristic: UUID) { if let c = characteristics[characteristic] { peripheral?.readValue(for: c) } }
    func write(_ data: Data, to characteristic: UUID) {
        if let c = characteristics[characteristic] { peripheral?.writeValue(data, for: c, type: .withResponse) }
    }
    func subscribe(_ characteristic: UUID) { if let c = characteristics[characteristic] { peripheral?.setNotifyValue(true, for: c) } }
    func unsubscribe(_ characteristic: UUID) { if let c = characteristics[characteristic] { peripheral?.setNotifyValue(false, for: c) } }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let sampled = HeatTelemetry.beginBurst(.bluetoothLink)
        defer { HeatTelemetry.endBurst(.bluetoothLink, sampled) }
        onEvent?(.power(central.state == .poweredOn))
        if central.state == .poweredOn, scanRequested { scan() }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let sampled = HeatTelemetry.beginBurst(.bluetoothLink)
        defer { HeatTelemetry.endBurst(.bluetoothLink, sampled) }
        guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else { return }
        let selected = UserDefaults.standard.string(forKey: "capture.device").flatMap(UUID.init(uuidString:))
        for p in restored where p.identifier != selected { central.cancelPeripheralConnection(p) }
        if let p = restored.first(where: { $0.identifier == selected }) {
            p.delegate = self; peripheral = p
            // A restored pending request may be a Battery Saver rest's delayed one: opening Recap replaces it.
            delayedPending = p.state == .connecting
            characteristics.removeAll()
            for service in p.services ?? [] {
                for characteristic in service.characteristics ?? [] {
                    if let id = BluetoothUUID.foundation(characteristic.uuid) { characteristics[id] = characteristic }
                }
            }
            if p.state == .connected { disconnectIntent.connectionEstablished(); signal = LinkSignalLog(connectedAt: CFAbsoluteTimeGetCurrent()) }
            onEvent?(.restored(p.identifier, connected: p.state == .connected, connecting: p.state == .connecting))
            onEvent?(.restoredCharacteristics(Set(characteristics.keys)))
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let sampled = HeatTelemetry.beginBurst(.bluetoothLink)
        defer { HeatTelemetry.endBurst(.bluetoothLink, sampled) }
        guard scanRequested else { return }
        stopScan(); self.peripheral = peripheral; onScanSelection?(peripheral.identifier)
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let sampled = HeatTelemetry.beginBurst(.bluetoothLink)
        defer { HeatTelemetry.endBurst(.bluetoothLink, sampled) }
        guard self.peripheral?.identifier == peripheral.identifier else { central.cancelPeripheralConnection(peripheral); return }
        delayedPending = false; swallowCancelledPending = false
        disconnectIntent.connectionEstablished()
        signal = LinkSignalLog(connectedAt: CFAbsoluteTimeGetCurrent())
        self.peripheral = peripheral; peripheral.delegate = self; onEvent?(.connected(peripheral.identifier))
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let sampled = HeatTelemetry.beginBurst(.bluetoothLink)
        defer { HeatTelemetry.endBurst(.bluetoothLink, sampled) }
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if swallowCancelledPending && peripheral.state == .connecting { swallowCancelledPending = false; return }
        delayedPending = false; swallowCancelledPending = false
        let requested = disconnectIntent.didDisconnect(error: error)
        if !requested { onEvent?(.signal(signal.summary(error: error, at: CFAbsoluteTimeGetCurrent()))) }
        signal = LinkSignalLog()
        characteristics.removeAll(); onEvent?(.disconnected(error?.localizedDescription ?? "Disconnected", requested: requested))
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let sampled = HeatTelemetry.beginBurst(.bluetoothLink)
        defer { HeatTelemetry.endBurst(.bluetoothLink, sampled) }
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if swallowCancelledPending && peripheral.state == .connecting { swallowCancelledPending = false; return }
        delayedPending = false; swallowCancelledPending = false
        onEvent?(.failed(error?.localizedDescription ?? "Connection failed"))
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_discovery", cost, scheduleFlush: false) }
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if let error { onEvent?(.error(error.localizedDescription)); return }
        discover(services: primaryServices, primary: true)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_discovery", cost, scheduleFlush: false) }
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if let error { onEvent?(.error(error.localizedDescription)) }
        for c in service.characteristics ?? [] {
            if let id = BluetoothUUID.foundation(c.uuid) { characteristics[id] = c }
        }
        remaining.remove(service.uuid)
        if remaining.isEmpty { onEvent?(.characteristics(Set(characteristics.keys), primary: primary)) }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        // Audio arrives about 50 times a second: recognize its known object without formatting and parsing a UUID string.
        let isAudio = characteristics[OmiGATT.audioData].map { $0 === characteristic } ?? false
        guard let id = isAudio ? OmiGATT.audioData : BluetoothUUID.foundation(characteristic.uuid) else { return }
        let cost = isAudio ? nil : HeatActivity.begin()
        let source = isAudio ? AwakeCPUProbe.Source.bluetoothAudio : .bluetooth(id)
        let sampled = HeatTelemetry.beginBurst(source)
        defer {
            if !isAudio { HeatActivity.end(id == OmiGATT.battery ? "ble_battery" : "ble_control", cost, scheduleFlush: false) }
            HeatTelemetry.endBurst(source, sampled)
        }
        if let error { onEvent?(.operationError(id, error.localizedDescription)); return }
        if signal.readDue(at: CFAbsoluteTimeGetCurrent()) { peripheral.readRSSI() }
        if let data = characteristic.value {
            onEvent?(.value(id, data))
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("ble_rssi", cost, scheduleFlush: false) }
        guard self.peripheral?.identifier == peripheral.identifier, error == nil else { return }
        signal.record(RSSI.intValue, at: CFAbsoluteTimeGetCurrent())
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        guard let id = BluetoothUUID.foundation(characteristic.uuid) else { return }
        let source = AwakeCPUProbe.Source.bluetooth(id)
        let sampled = HeatTelemetry.beginBurst(source)
        defer { HeatTelemetry.endBurst(source, sampled) }
        if let error { onEvent?(.operationError(id, error.localizedDescription)); return }
        if characteristic.isNotifying { onEvent?(.subscribed(id)) }
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        guard let id = BluetoothUUID.foundation(characteristic.uuid) else { return }
        let source = AwakeCPUProbe.Source.bluetooth(id)
        let sampled = HeatTelemetry.beginBurst(source)
        defer { HeatTelemetry.endBurst(source, sampled) }
        if let error { onEvent?(.operationError(id, error.localizedDescription)) }
        else { onEvent?(.written(id)) }
    }
}

/// One normalization for service filters and every characteristic lookup/callback.
enum BluetoothUUID {
    static func foundation(_ uuid: CBUUID) -> UUID? {
        let value = uuid.uuidString
        if value.count == 4 { return UUID(uuidString: "0000\(value)-0000-1000-8000-00805F9B34FB") }
        if value.count == 8 { return UUID(uuidString: "\(value)-0000-1000-8000-00805F9B34FB") }
        return UUID(uuidString: value)
    }
    static func coreBluetooth(_ uuid: UUID) -> CBUUID {
        let value = uuid.uuidString
        if value.hasPrefix("0000"), value.hasSuffix("-0000-1000-8000-00805F9B34FB") {
            return CBUUID(string: String(value.dropFirst(4).prefix(4)))
        }
        return CBUUID(nsuuid: uuid)
    }
}
