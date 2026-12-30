import Foundation
import MetricKit
import Sentry

/// Sends system kills to Sentry: the watchdog (0x8BADF00D), a file lock held in the background (0xDEAD10CC) and other
/// SIGKILLs that end the app with no chance to write a crash report. Sentry's own crash handler can't see these, its
/// watchdog heuristic only counts foreground kills, and its MetricKit hook skips crash diagnostics. iOS hands the
/// diagnostic over at the next launch; only the kill reason, codes, build and stack addresses are sent, through the
/// same scrubbing as every other event. Other crashes are left to Sentry's handler so nothing is reported twice.
final class SystemKillReporter: NSObject, MXMetricManagerSubscriber {
    static let shared = SystemKillReporter()

    func start() { MXMetricManager.shared.add(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for diagnostic in payload.crashDiagnostics ?? [] {
                guard let report = SystemKillReport(json: diagnostic.jsonRepresentation()) else { continue }
                // The scope is this launch's, not the killed one's: no breadcrumbs from a different run.
                SentrySDK.capture(event: report.event(at: payload.timeStampEnd)) { $0.clearBreadcrumbs() }
            }
        }
    }
}

/// The parts of a MetricKit crash diagnostic worth sending, read from its JSON so it can be tested without MetricKit.
struct SystemKillReport: Equatable {
    struct StackFrame: Equatable {
        let binaryUUID: String?
        let binaryName: String?
        let address: UInt64
        let offset: UInt64
        var imageAddress: UInt64? { binaryUUID != nil && offset <= address ? address - offset : nil }
    }
    struct Stack: Equatable {
        let crashed: Bool
        /// Outermost caller first, as Sentry expects.
        let frames: [StackFrame]
    }

    static let sigkill = 9

    let terminationReason: String?
    let exceptionType: Int?
    let exceptionCode: Int?
    let appVersion: String?
    let appBuild: String?
    let threads: [Stack]

    /// Nil unless the diagnostic is a SIGKILL that happened in the background; other crashes already reach Sentry
    /// through its crash handler and foreground kills through its watchdog heuristic, so nothing is reported twice.
    init?(json: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let meta = root["diagnosticMetaData"] as? [String: Any],
              (meta["signal"] as? NSNumber)?.intValue == Self.sigkill else { return nil }
        let reason = meta["terminationReason"] as? String
        if reason?.lowercased().contains("processvisibility: foreground") == true { return nil }
        terminationReason = reason.map(Self.withoutPaths)
        exceptionType = (meta["exceptionType"] as? NSNumber)?.intValue
        exceptionCode = (meta["exceptionCode"] as? NSNumber)?.intValue
        appVersion = meta["appVersion"] as? String
        appBuild = meta["appBuildVersion"] as? String
        let stacks = (root["callStackTree"] as? [String: Any])?["callStacks"] as? [[String: Any]] ?? []
        threads = stacks.map { stack in
            // A crash stack is a chain: each frame's one sub-frame is its caller, innermost frame first.
            var chain: [StackFrame] = []
            var next = (stack["callStackRootFrames"] as? [[String: Any]])?.first
            while let node = next {
                if let address = (node["address"] as? NSNumber)?.uint64Value {
                    chain.append(StackFrame(binaryUUID: node["binaryUUID"] as? String, binaryName: node["binaryName"] as? String,
                                       address: address, offset: (node["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value ?? 0))
                }
                next = (node["subFrames"] as? [[String: Any]])?.first
            }
            return Stack(crashed: stack["threadAttributed"] as? Bool ?? false, frames: chain.reversed())
        }
    }

    /// Lock-held reasons name the files (container paths); only the file name is kept.
    static func withoutPaths(_ text: String) -> String {
        text.replacingOccurrences(of: #"/[^\s,;:]*/([^/\s,;:]+)"#, with: "<path>/$1", options: .regularExpression)
    }

    var kind: String {
        let reason = terminationReason?.lowercased() ?? ""
        if reason.contains("8badf00d") { return "WatchdogTermination" }
        if reason.contains("dead10cc") { return "LockHeldInBackground" }
        if reason.contains("c00010ff") { return "ThermalTermination" }
        return "SystemKill"
    }

    func event(at timestamp: Date) -> Event {
        let event = Event(level: .fatal)
        event.timestamp = timestamp
        if let appVersion, let appBuild, let bundle = Bundle.main.bundleIdentifier {
            event.releaseName = "\(bundle)@\(appVersion)+\(appBuild)"
            event.dist = appBuild
        }
        let mechanism = Mechanism(type: "mx_crash_diagnostic")
        mechanism.handled = false
        var data: [String: Any] = ["signal": Self.sigkill]
        if let exceptionType { data["exception_type"] = exceptionType }
        if let exceptionCode { data["exception_code"] = exceptionCode }
        mechanism.data = data
        let exception = Exception(value: terminationReason ?? "Killed by the system (SIGKILL)", type: kind)
        exception.mechanism = mechanism

        var images: [String: DebugMeta] = [:]
        event.threads = threads.enumerated().map { index, thread in
            let sentryThread = SentryThread(threadId: NSNumber(value: index))
            sentryThread.crashed = NSNumber(value: thread.crashed)
            sentryThread.stacktrace = SentryStacktrace(frames: thread.frames.map { frame in
                let sentryFrame = Frame()
                sentryFrame.instructionAddress = Self.hex(frame.address)
                sentryFrame.package = frame.binaryName
                if let image = frame.imageAddress, let uuid = frame.binaryUUID {
                    sentryFrame.imageAddress = Self.hex(image)
                    if images[uuid] == nil {
                        let meta = DebugMeta()
                        meta.type = "macho"
                        meta.debugID = uuid
                        meta.codeFile = frame.binaryName
                        meta.imageAddress = Self.hex(image)
                        images[uuid] = meta
                    }
                }
                return sentryFrame
            }, registers: [:])
            return sentryThread
        }
        let crashed = event.threads?.first { $0.crashed?.boolValue == true } ?? event.threads?.first
        exception.stacktrace = crashed?.stacktrace
        exception.threadId = crashed?.threadId
        event.exceptions = [exception]
        event.debugMeta = Array(images.values)
        return event
    }

    private static func hex(_ value: UInt64) -> String { String(format: "0x%016llx", value) }
}
