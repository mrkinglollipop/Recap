import Darwin
import Foundation

/// UIKit reports background entry, not actual suspension. An edge is evidence that a
/// callback ran. Time between edges includes time spent suspended.
final class AwakeCPUProbe {
    struct Source: Equatable {
        let name: String
        let detail: String?

        private init(_ name: String, _ detail: String? = nil) {
            self.name = name
            self.detail = detail
        }

        static let launch = Source("other", "launch")
        static let foreground = Source("other", "foreground")
        static let background = Source("other", "background")
        static let termination = Source("other", "termination")
        static let urlSession = Source("other", "url_session")
        static let processing = Source("background_refresh", "processing")
        static let claude = Source("background_refresh", "claude_feed")
        static let snapshot = Source("background_refresh", "snapshot")
        static let transcription = Source("background_refresh", "transcription")
        static let charging = Source("background_refresh", "pendant_charging")
        static let push = Source("push")
        static let location = Source("location")
        static let timer = Source("timer")
        static let audioSession = Source("audio_session")
        static let bluetoothLink = Source("bluetooth", "link")
        static let bluetoothAudio = Source("bluetooth", "audio")

        static func bluetooth(_ id: UUID) -> Source {
            Source("bluetooth", characteristics[id] ?? "other_characteristic")
        }

        private static let characteristics: [UUID: String] = [
            OmiGATT.audioData: "audio", OmiGATT.battery: "battery", OmiGATT.chargingStatus: "charging",
            OmiGATT.storageControl: "storage_control", OmiGATT.storageStatus: "storage_status",
            OmiGATT.codec: "codec", OmiGATT.captureMute: "capture_mute", OmiGATT.button: "button",
            OmiGATT.timeRead: "time", OmiGATT.timeWrite: "time", OmiGATT.features: "features",
            OmiGATT.accelerometer: "motion", OmiGATT.micGain: "mic_gain", OmiGATT.ledDimRatio: "led",
            OmiGATT.model: "model", OmiGATT.serial: "serial", OmiGATT.firmware: "firmware",
            OmiGATT.hardware: "hardware", OmiGATT.manufacturer: "manufacturer", OmiGATT.diagnostics: "diagnostics",
            OmiGATT.haptic: "haptic"
        ]
    }

    enum Edge: String { case enter, leave, lifecycle }

    struct ThreadCPU {
        let nanoseconds: UInt64
        let name: String
    }

    struct Snapshot {
        let elapsedTicks: UInt64
        let cpuNanoseconds: UInt64
        let wakeups: [UInt64]?
        let threads: [UInt64: ThreadCPU]
    }

    struct Timeline {
        private var previous: (Source, Edge, Snapshot)?
        private var sequence = 0

        mutating func record(_ next: Snapshot, source: Source, edge: Edge, background: Bool,
                             at date: Date, pid: Int, elapsed: (UInt64) -> UInt64) -> [String: Any] {
            defer { previous = (source, edge, next) }
            sequence += 1
            var mark: [String: Any] = [
                "subsystem": "awake_cpu", "timestamp": HeatOutbox.timestamp(date), "state": edge.rawValue,
                "wake": source.name, "background": background, "pid": pid, "sample": sequence, "threads_seen": next.threads.count
            ]
            mark["detail"] = source.detail
            let prior = previous?.2
            if let (priorSource, priorEdge, prior) = previous {
                mark["from_wake"] = priorSource.name
                mark["from_detail"] = priorSource.detail
                mark["from_edge"] = priorEdge.rawValue
                mark["elapsed_ms"] = Self.milliseconds(elapsed(Self.delta(next.elapsedTicks, prior.elapsedTicks)))
            } else {
                mark["baseline"] = true
            }
            let cpu = Self.delta(next.cpuNanoseconds, prior?.cpuNanoseconds ?? 0)
            mark["cpu_ms"] = Self.milliseconds(cpu)

            let threads = next.threads.compactMap { id, thread -> (UInt64, ThreadCPU)? in
                let earlier: UInt64
                if let prior {
                    guard let matched = prior.threads[id] else { return nil }
                    earlier = matched.nanoseconds
                } else {
                    earlier = 0
                }
                guard thread.nanoseconds > earlier else { return nil }
                return (id, ThreadCPU(nanoseconds: thread.nanoseconds - earlier, name: thread.name))
            }.sorted {
                $0.1.nanoseconds != $1.1.nanoseconds ? $0.1.nanoseconds > $1.1.nanoseconds : $0.0 < $1.0
            }
            let matched = threads.reduce(UInt64(0)) { $0 + $1.1.nanoseconds }
            mark["other_cpu_ms"] = Self.milliseconds(Self.delta(cpu, matched))
            mark["thread_sample_skew_ms"] = Self.milliseconds(Self.delta(matched, cpu))
            // Small enough to compact 500 marks within the existing upload limit.
            let namedLimit = 6
            mark["threads"] = threads.prefix(namedLimit).map { id, thread -> [String: Any] in
                ["id": id, "name": thread.name, "cpu_ms": Self.milliseconds(thread.nanoseconds)]
            }
            mark["remaining_thread_cpu_ms"] = Self.milliseconds(threads.dropFirst(namedLimit).reduce(0) { $0 + $1.1.nanoseconds })
            if let before = prior?.wakeups, let after = next.wakeups {
                mark["wakeups"] = zip(after, before).map { Self.delta($0.0, $0.1) }
            } else if prior == nil {
                mark["wakeups"] = next.wakeups
            }
            return mark
        }

        private static func delta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
            current >= previous ? current - previous : 0
        }
        private static func milliseconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds / 10_000) / 100 }
    }

    /// One paired sample per callback family every 30 seconds. A repeating timer should not hide
    /// the nearby Bluetooth sample. Lifecycle and OS task edges bypass this gate.
    struct BurstGate {
        private var lastTicks: [String: UInt64] = [:]
        mutating func take(_ source: Source, at ticks: UInt64, interval: UInt64) -> Bool {
            if let last = lastTicks[source.name], ticks &- last < interval { return false }
            lastTicks[source.name] = ticks
            return true
        }
    }

    private let lock = NSLock()
    private var timeline = Timeline()
    private var gate = BurstGate()
    private var background = false
    private var mainThreadID: UInt64?
    private static let timebase: mach_timebase_info_data_t = {
        var value = mach_timebase_info_data_t()
        _ = mach_timebase_info(&value)
        return value
    }()
    private static let pid = Int(getpid())
    private static let burstTicks = 30_000_000_000 * UInt64(timebase.denom) / UInt64(timebase.numer)

    func edge(_ source: Source, _ edge: Edge, background: Bool? = nil) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        if let background { self.background = background }
        return capture(source, edge, at: mach_continuous_time())
    }

    /// No Mach snapshot, file write or queued work for rejected events.
    func beginBurst(_ source: Source) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard background else { return nil }
        let now = mach_continuous_time()
        guard gate.take(source, at: now, interval: Self.burstTicks) else { return nil }
        return capture(source, .enter, at: now)
    }

    private func capture(_ source: Source, _ edge: Edge, at ticks: UInt64) -> [String: Any]? {
        let cost = HeatActivity.begin()
        defer { HeatActivity.end("awake_cpu_probe", cost, scheduleFlush: false) }
        var task = task_absolutetime_info_data_t()
        guard Self.taskInfo(TASK_ABSOLUTETIME_INFO, &task) else { return nil }
        var power = task_power_info_data_t()
        let wakeups = Self.taskInfo(TASK_POWER_INFO, &power)
            ? [power.task_interrupt_wakeups, power.task_platform_idle_wakeups,
               power.task_timer_wakeups_bin_1, power.task_timer_wakeups_bin_2] : nil
        let snapshot = Snapshot(elapsedTicks: ticks, cpuNanoseconds: Self.nanoseconds(task.total_user + task.total_system),
                                wakeups: wakeups, threads: readThreads())
        return timeline.record(snapshot, source: source, edge: edge, background: background, at: Date(),
                               pid: Self.pid, elapsed: Self.nanoseconds)
    }

    private func readThreads() -> [UInt64: ThreadCPU] {
        var ports: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &ports, &count) == KERN_SUCCESS, let ports else { return [:] }
        let threads = UnsafeBufferPointer(start: ports, count: Int(count))
        defer {
            for port in threads { mach_port_deallocate(mach_task_self_, port) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: ports)),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }

        let currentMain = pthread_main_np() != 0 ? pthread_mach_thread_np(pthread_self()) : nil
        var sampled: [UInt64: ThreadCPU] = [:]
        for port in threads {
            var identity = thread_identifier_info_data_t()
            guard Self.threadInfo(port, THREAD_IDENTIFIER_INFO, &identity) else { continue }
            if port == currentMain { mainThreadID = identity.thread_id }
            var info = thread_extended_info_data_t()
            guard Self.threadInfo(port, THREAD_EXTENDED_INFO, &info) else { continue }
            let name = identity.thread_id == mainThreadID ? "main" : withUnsafeBytes(of: &info.pth_name) {
                Self.threadRole(String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self))
            }
            sampled[identity.thread_id] = ThreadCPU(nanoseconds: info.pth_user_time + info.pth_system_time, name: name)
        }
        return sampled
    }

    /// Pthread names are free text. Keep only fixed labels and known system families.
    static func threadRole(_ name: String) -> String {
        if name.isEmpty { return "unnamed" }
        if name == "com.apple.uikit.eventfetch-thread" { return "UIKit-eventfetch" }
        if name == "com.apple.NSURLConnectionLoader" { return "URL-loading" }
        if name.hasPrefix("com.apple.CFNetwork") { return "CFNetwork" }
        if name.hasPrefix("com.apple.coreaudio") { return "CoreAudio" }
        if name.hasPrefix("com.apple.CoreBluetooth") { return "CoreBluetooth" }
        if name.hasPrefix("com.apple.SwiftUI") { return "SwiftUI" }
        if name.hasPrefix("com.apple.root.") { return "dispatch-root" }
        if name == "recap.heat-telemetry" { return "heat-telemetry" }
        return "other"
    }

    private static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        UInt64(Double(ticks) * Double(timebase.numer) / Double(timebase.denom))
    }

    private static func taskInfo<T>(_ flavor: Int32, _ info: inout T) -> Bool {
        var count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        return withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(flavor), $0, &count) == KERN_SUCCESS
            }
        }
    }

    private static func threadInfo<T>(_ port: thread_t, _ flavor: Int32, _ info: inout T) -> Bool {
        var count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        return withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                thread_info(port, thread_flavor_t(flavor), $0, &count) == KERN_SUCCESS
            }
        }
    }
}
