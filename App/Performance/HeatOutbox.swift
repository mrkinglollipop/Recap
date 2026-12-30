import Foundation

/// File-level logic for heat telemetry, kept apart from MetricKit so tests can drive it with a temporary folder.
/// Activity marks use fixed names. CPU samples add numeric counts and fixed thread/source labels.
/// No transcript, title, person name or audio bytes go in.
enum HeatOutbox {
    /// A file never holds more marks than this, so a backlog folds into a few files and each stays small.
    static let marksPerFile = 500
    /// Files sent in one upload pass; the next launch, background entry or timer tick sends the rest.
    static let uploadsPerPass = 500

    enum Outcome: Equatable { case accepted, rejected, retryLater }

    struct Summary: Equatable {
        var accepted = 0
        var rejected = 0
        var stopped = false
    }

    /// What one reply means for the file that was sent. A permanent refusal of this one file (too large,
    /// malformed) drops it; a signed-out, missing, busy or failing server keeps it and ends the pass.
    static func result(forStatus status: Int?) -> Outcome {
        guard let status else { return .retryLater }
        switch status {
        case 200..<300: return .accepted
        case 401, 403, 404, 408, 425, 429: return .retryLater
        case 400..<500: return .rejected
        default: return .retryLater
        }
    }

    static func timestamp(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    /// The envelope the server's `/v1/diagnostics/metrics` route takes.
    static func envelope(kind: String, payload: Any, build: String, at date: Date) -> Data? {
        let value: [String: Any] = ["kind": kind, "recorded_at": timestamp(date), "build": build, "payload": payload]
        return try? JSONSerialization.data(withJSONObject: value)
    }

    /// Names start with the time. The modification date, not the name, orders uploads, since older files have random names.
    @discardableResult
    static func write(_ data: Data, to directory: URL, files: FileManager, at date: Date = Date()) -> URL? {
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(timestamp(date))-\(UUID().uuidString).json")
        return (try? data.write(to: url, options: .atomic)) == nil ? nil : url
    }

    /// Pending files, oldest first.
    static func pending(in directory: URL, files: FileManager) -> [URL] {
        let key = URLResourceKey.contentModificationDateKey
        guard let urls = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key]) else { return [] }
        let dated = urls.filter { $0.pathExtension == "json" }
            .map { ($0, (try? $0.resourceValues(forKeys: [key]).contentModificationDate) ?? Date.distantPast) }
        return dated.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.lastPathComponent < $1.0.lastPathComponent }.map { $0.0 }
    }

    private struct MarkFile {
        let url: URL
        let marks: [[String: Any]]
        let modified: Date
    }

    /// Folds small mark files (the one-mark files older builds wrote, and short windows) into files of up to
    /// `marksPerFile` marks, so a backlog uploads as a few requests. Every mark is kept, in order. Metric and
    /// diagnostic files are left alone. A merged file keeps its oldest source's age, so merging never extends retention.
    @discardableResult
    static func compact(in directory: URL, files: FileManager) -> Int {
        let key = URLResourceKey.contentModificationDateKey
        var byBuild: [String: [MarkFile]] = [:]
        for url in pending(in: directory, files: files) {
            guard let data = try? Data(contentsOf: url),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["kind"] as? String == "mark", let build = object["build"] as? String,
                  let payload = object["payload"] as? [String: Any] else { continue }
            let marks: [[String: Any]]
            if let list = payload["marks"] as? [[String: Any]] {
                marks = list
            } else if payload["subsystem"] != nil {
                marks = [payload]
            } else {
                continue
            }
            guard marks.count < marksPerFile else { continue }
            let modified = (try? url.resourceValues(forKeys: [key]).contentModificationDate) ?? Date.distantPast
            byBuild[build, default: []].append(MarkFile(url: url, marks: marks, modified: modified))
        }
        var merged = 0
        for (build, entries) in byBuild where entries.count > 1 {
            var index = 0
            while index < entries.count {
                var batch: [[String: Any]] = []
                var sources: [MarkFile] = []
                while index < entries.count, batch.count + entries[index].marks.count <= marksPerFile {
                    batch += entries[index].marks
                    sources.append(entries[index])
                    index += 1
                }
                if sources.isEmpty { index += 1; continue }
                guard sources.count > 1 else { continue }
                let newest = batch.compactMap { ($0["timestamp"] as? NSNumber)?.int64Value }.max() ?? 0
                guard let data = envelope(kind: "mark", payload: ["marks": batch], build: build, at: Date(timeIntervalSince1970: Double(newest) / 1000)),
                      let url = write(data, to: directory, files: files) else { continue }
                try? files.setAttributes([.modificationDate: sources[0].modified], ofItemAtPath: url.path)
                for source in sources { try? files.removeItem(at: source.url) }
                merged += sources.count
            }
        }
        return merged
    }

    /// Folder upkeep in the order that loses nothing: drop what is older than seven days, fold the small mark files
    /// together, and only then apply the count cap, so a large backlog is compacted before any of it is dropped.
    static func maintain(in directory: URL, files: FileManager, retention: inout HeatTelemetry.Retention, at now: Date = Date()) {
        retention.prune(in: directory, files: files, at: now, force: true, enforcingCap: false)
        compact(in: directory, files: files)
        retention.prune(in: directory, files: files, at: now, force: true)
    }

    /// Sends pending files oldest first. A file the server refuses for good is deleted and the pass goes on;
    /// only a failure that may pass (offline, signed out, server error) stops it, with the files kept.
    static func drain(in directory: URL, files: FileManager, limit: Int = uploadsPerPass,
                      send: (Data) async -> Outcome) async -> Summary {
        var summary = Summary()
        for url in pending(in: directory, files: files).prefix(limit) {
            guard let body = try? Data(contentsOf: url) else { continue }
            switch await send(body) {
            case .accepted:
                summary.accepted += 1
                try? files.removeItem(at: url)
            case .rejected:
                summary.rejected += 1
                try? files.removeItem(at: url)
            case .retryLater:
                summary.stopped = true
                return summary
            }
        }
        return summary
    }
}

/// Marks wait here and leave as one file per window, instead of one file per mark.
struct HeatMarkBuffer {
    /// A busy window flushes early at this many marks.
    static let limit = 200
    private(set) var marks: [[String: Any]] = []

    var isEmpty: Bool { marks.isEmpty }
    var isFull: Bool { marks.count >= Self.limit }

    mutating func add(subsystem: String, state: String, at date: Date) {
        marks.append(["timestamp": HeatOutbox.timestamp(date), "subsystem": subsystem, "state": state])
    }

    mutating func add(_ mark: [String: Any]) { marks.append(mark) }

    mutating func take() -> [[String: Any]] {
        defer { marks = [] }
        return marks
    }
}
