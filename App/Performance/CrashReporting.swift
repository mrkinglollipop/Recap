import Foundation
import Sentry

/// Crash and hang reports to Sentry (free plan), for TestFlight and App Store builds only.
///
/// Recap holds private recordings and transcripts, so the report carries only what a crash
/// needs: stack traces, the build, the device model and OS, and system events such as
/// "went to background" or "low memory". Nothing the user said or wrote leaves the phone:
/// no transcripts, audio, recaps, names, screenshots, view hierarchies, session replay,
/// network requests, or logs. Tracing and profiling are off, so it costs no battery
/// beyond the crash handler itself.
enum CrashReporting {
    /// The project's public client key, RECAP_SENTRY_DSN in Config/Recap.xcconfig; empty turns reports off.
    /// A DSN only lets a client send events, so it is safe to ship in the app; uploads and reads need a
    /// separate auth token kept in CI secrets.
    static let dsn: String? = (Bundle.main.object(forInfoDictionaryKey: "RecapSentryDSN") as? String).flatMap { $0.isEmpty ? nil : $0 }

    /// System breadcrumb categories the SDK records without any app content.
    static let allowedBreadcrumbCategories: Set<String> = ["app.lifecycle", "device.event", "device.orientation"]
    /// Longest exception message kept, enough for Swift runtime messages such as
    /// "Unexpectedly found nil while unwrapping an Optional value".
    static let maxExceptionValueLength = 200

    static func start() {
        #if DEBUG
        return
        #else
        guard let dsn, NormalLaunch.allowed, NSClassFromString("XCTestCase") == nil else { return }
        SentrySDK.start { options in configure(options, dsn: dsn) }
        BackgroundRetryDiagnostics.capture = { operation, code in
            let event = Event(level: .error)
            event.exceptions = [Exception(value: "\(operation): \(code)", type: "BackgroundRetry")]
            SentrySDK.capture(event: event) { $0.clearBreadcrumbs() }
        }
        ModelLoadGuard.shared.lastRunCrashed = { SentrySDK.crashedLastRun }
        SystemKillReporter.shared.start()
        #endif
    }

    static func configure(_ options: Options, dsn: String) {
        options.dsn = dsn
        options.environment = environment
        options.sendDefaultPii = false

        // Nothing visual, no replay.
        options.attachScreenshot = false
        options.attachViewHierarchy = false
        options.sessionReplay.sessionSampleRate = 0
        options.sessionReplay.onErrorSampleRate = 0

        // No tracing or profiling: lightest on CPU and battery.
        options.tracesSampleRate = nil
        options.enableAutoPerformanceTracing = false
        options.enableUIViewControllerTracing = false
        options.enableUserInteractionTracing = false
        options.enableNetworkTracking = false
        options.enableFileIOTracing = false
        options.enableCoreDataTracing = false
        options.enableDataSwizzling = false
        options.enableFileManagerSwizzling = false
        options.enableSwizzling = false

        // No network data: request URLs and bodies can carry conversation content.
        options.enableNetworkBreadcrumbs = false
        options.enableCaptureFailedRequests = false

        // JANK1: MetricKit reports hangs daily. Sentry also watches the main thread while Recap is active
        // and reports hangs of 1 s or more with a stack, covering cases MetricKit misses.
        // No tracing, profiling or screenshots are collected by this tracker.
        options.enableAppHangTracking = true
        options.appHangTimeoutInterval = 1
        options.enableMetricKit = true
        options.enableMetricKitRawPayload = false

        // Out-of-memory and watchdog kills matter for an app that records all day. A development
        // install replaces the running app under the same build number, which the SDK can't tell
        // apart from a watchdog kill, so dev builds leave this off to avoid a false fatal per install.
        options.enableWatchdogTerminationTracking = environment != "development"
        options.enableAutoSessionTracking = true

        options.maxBreadcrumbs = 30
        options.beforeBreadcrumb = { breadcrumb in scrub(breadcrumb) }
        options.beforeSend = { event in scrub(event) }
    }

    /// Keeps only SDK-generated system breadcrumbs (lifecycle, memory, battery, orientation).
    static func scrub(_ breadcrumb: Breadcrumb) -> Breadcrumb? {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("sentry_breadcrumb", cost, scheduleFlush: false) }
        return allowedBreadcrumbCategories.contains(breadcrumb.category) ? breadcrumb : nil
    }

    /// Removes anything about the person from an event before it leaves the device.
    static func scrub(_ event: Event) -> Event? {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("sentry_event", cost) }
        if isIdleMainThreadHang(event) { return nil }
        // Keep only the random install ID. An explicit placeholder IP stops Sentry from using the
        // connection's address, which it otherwise turns into a city-level location.
        let user = User(userId: event.user?.userId ?? "unknown")
        user.ipAddress = "0.0.0.0"
        event.user = user
        event.serverName = nil
        event.request = nil
        event.extra = nil
        event.message = nil
        event.breadcrumbs = event.breadcrumbs?.filter { allowedBreadcrumbCategories.contains($0.category) }
        if var context = event.context {
            context["device"]?["name"] = nil
            context.removeValue(forKey: "user")
            event.context = context
        }
        event.exceptions?.forEach { exception in
            if let value = exception.value, value.count > maxExceptionValueLength {
                exception.value = String(value.prefix(maxExceptionValueLength))
            }
        }
        return event
    }

    /// An app hang whose main-thread stack is the run loop waiting for work (`__CFRunLoopServiceMachPort`
    /// down to `mach_msg2_trap`) was not a hang: nothing was running on the main thread when the SDK looked.
    /// Sentry's App Hangs V2 can send these while an app runs in the background. Drop them in `beforeSend`;
    /// a real hang shows app or system work on the main thread and is still sent.
    static func isIdleMainThreadHang(_ event: Event) -> Bool {
        guard let exception = event.exceptions?.first,
              exception.mechanism?.type == "AppHang" || exception.type?.contains("App Hang") == true,
              let frames = exception.stacktrace?.frames, let last = frames.last?.function,
              last.hasPrefix("mach_msg") else { return false }
        guard let wait = frames.lastIndex(where: { $0.function == "__CFRunLoopServiceMachPort" }) else { return false }
        return frames[(wait + 1)...].allSatisfy { $0.function?.hasPrefix("mach_msg") == true }
    }

    /// Development installs carry an embedded provisioning profile; TestFlight and App Store builds don't.
    private static var environment: String {
        if Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil { return "development" }
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? "testflight" : "production"
    }
}
