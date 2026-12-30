import Foundation
import GRDB
import os

/// A retry can run against an unreadable database, so reporting must not need that database.
enum BackgroundRetryDiagnostics {
    static let rollupFallback = "rollup_read_fallback"

    struct ReadFailure: Error {
        let operation: String
        let underlying: Error
    }

    /// The app installs the Sentry sink at launch. Only fixed operation names and safe codes reach it.
    static var capture: ((String, String) -> Void)?
    /// The app also defers the per-build check to its existing telemetry queue.
    static var enqueue: ((String, String) -> Void)?
    /// The main database file, set when storage opens it. A can't-open report probes it (below).
    static var databasePath: String?
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "BackgroundRetry")
    private static let seen = FirstOccurrences()

    static func record(_ operation: String, _ error: Error, dataErrorsOnly: Bool = true) {
        guard !(error is CancellationError),
              let code = code(for: error, dataErrorsOnly: dataErrorsOnly) else { return }
        record(operation, code: code)
    }

    static func recordMalformedResponse(_ operation: String) { record(operation, code: "decode_shape") }

    private static func record(_ operation: String, code: String) {
        guard seen.insert(operation: operation, code: code) else { return }
        if let enqueue { enqueue(operation, code) } else { emit(operation, code) }
    }

    static func emit(_ operation: String, _ code: String) {
        log.error("\(operation, privacy: .public) failed: \(code, privacy: .public)")
        HeatActivity.count("background_error.\(operation).\(code)")
        capture?(operation, code)
    }

    /// Never use localizedDescription, SQL, arguments, paths or decoding context here.
    static func code(for error: Error, dataErrorsOnly: Bool) -> String? {
        if let database = error as? DatabaseError {
            let code = "sqlite_\(database.extendedResultCode.rawValue)"
            // SQLITE_CANTOPEN says only that the system refused a file.
            // Opening the main file again right away says why, with a fixed word and no path.
            return database.resultCode == .SQLITE_CANTOPEN ? code + "_" + openProbe(databasePath) : code
        }
        switch error {
        case DecodingError.dataCorrupted: return "decode_corrupt"
        case DecodingError.keyNotFound: return "decode_key"
        case DecodingError.typeMismatch: return "decode_type"
        case DecodingError.valueNotFound: return "decode_value"
        default: return dataErrorsOnly ? nil : "unavailable"
        }
    }

    /// "open_ok": the file opens now (a passing refusal or a sidecar/temp file); "locked": data
    /// protection or permissions refused it; "fds": the process is out of file descriptors;
    /// "missing": the file is gone (moved or replaced underneath).
    static func openProbe(_ path: String?) -> String {
        guard let path, path != ":memory:" else { return "nopath" }
        let descriptor = open(path, O_RDONLY | O_NONBLOCK)
        if descriptor >= 0 { close(descriptor); return "open_ok" }
        switch errno {
        case EPERM, EACCES: return "locked"
        case EMFILE, ENFILE: return "fds"
        case ENOENT: return "missing"
        default: return "errno\(errno)"
        }
    }

    final class FirstOccurrences: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []

        func insert(operation: String, code: String) -> Bool {
            lock.withLock { keys.insert(operation + "." + code).inserted }
        }
    }
}
