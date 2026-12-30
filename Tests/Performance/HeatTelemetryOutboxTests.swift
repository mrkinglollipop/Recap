import XCTest
@testable import Recap

final class HeatTelemetryOutboxTests: XCTestCase {
    private let files = FileManager.default
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testDrainsABacklogInOnePass() async throws {
        try await withDirectoryAsync { directory in
            for index in 0..<50 { try legacyMark(in: directory, subsystem: "transcription", at: index) }
            HeatOutbox.compact(in: directory, files: files)
            let sent = Sent()
            let summary = await HeatOutbox.drain(in: directory, files: files) { body in await sent.add(body); return .accepted }
            let bodies = await sent.bodies
            XCTAssertEqual(summary, HeatOutbox.Summary(accepted: 1, rejected: 0, stopped: false))
            XCTAssertEqual(bodies.count, 1)
            XCTAssertTrue(HeatOutbox.pending(in: directory, files: files).isEmpty)
        }
    }

    func testRejectedFileDoesNotBlockTheRest() async throws {
        try await withDirectoryAsync { directory in
            // Metric files are not folded, so each is its own request. The oversized one is refused for good.
            for index in 0..<5 {
                let kind = index == 2 ? "diagnostic" : "metric"
                let data = try XCTUnwrap(HeatOutbox.envelope(kind: kind, payload: ["n": index], build: "1", at: now))
                let url = try XCTUnwrap(HeatOutbox.write(data, to: directory, files: files, at: now.addingTimeInterval(Double(index))))
                try files.setAttributes([.modificationDate: now.addingTimeInterval(Double(index))], ofItemAtPath: url.path)
            }
            let sent = Sent()
            let summary = await HeatOutbox.drain(in: directory, files: files) { body in
                await sent.add(body)
                return String(decoding: body, as: UTF8.self).contains("\"diagnostic\"") ? .rejected : .accepted
            }
            let bodies = await sent.bodies
            XCTAssertEqual(summary, HeatOutbox.Summary(accepted: 4, rejected: 1, stopped: false))
            XCTAssertEqual(bodies.count, 5)
            XCTAssertTrue(HeatOutbox.pending(in: directory, files: files).isEmpty)
        }
    }

    func testTransientFailureKeepsFilesAndStops() async throws {
        try await withDirectoryAsync { directory in
            for index in 0..<3 {
                let data = try XCTUnwrap(HeatOutbox.envelope(kind: "metric", payload: ["n": index], build: "1", at: now))
                let url = try XCTUnwrap(HeatOutbox.write(data, to: directory, files: files, at: now))
                try files.setAttributes([.modificationDate: now.addingTimeInterval(Double(index))], ofItemAtPath: url.path)
            }
            let summary = await HeatOutbox.drain(in: directory, files: files) { _ in .retryLater }
            XCTAssertEqual(summary, HeatOutbox.Summary(accepted: 0, rejected: 0, stopped: true))
            XCTAssertEqual(HeatOutbox.pending(in: directory, files: files).count, 3)
        }
    }

    func testStatusMapping() {
        XCTAssertEqual(HeatOutbox.result(forStatus: 204), .accepted)
        XCTAssertEqual(HeatOutbox.result(forStatus: 413), .rejected)
        XCTAssertEqual(HeatOutbox.result(forStatus: 422), .rejected)
        for status in [401, 429, 500, 503] { XCTAssertEqual(HeatOutbox.result(forStatus: status), .retryLater) }
        XCTAssertEqual(HeatOutbox.result(forStatus: nil), .retryLater)
    }

    func testCapDropsTheOldestFilesFirst() throws {
        try withDirectory { directory in
            var urls: [URL] = []
            for index in 0..<10 { urls.append(try entry(in: directory, modified: now.addingTimeInterval(Double(index - 100)))) }
            var retention = HeatTelemetry.Retention(maxFiles: 4)
            retention.prune(in: directory, files: files, at: now)
            let left = Set(HeatOutbox.pending(in: directory, files: files).map(\.lastPathComponent))
            XCTAssertEqual(left, Set(urls.suffix(4).map(\.lastPathComponent)))
        }
    }

    func testMaintenanceCompactsALargeBacklogBeforeTheCapDropsAnything() throws {
        try withDirectory { directory in
            for index in 0..<1_100 { try legacyMark(in: directory, subsystem: "transcription", at: index) }
            var retention = HeatTelemetry.Retention(maxFiles: 1_000)
            HeatOutbox.maintain(in: directory, files: files, retention: &retention, at: now)
            XCTAssertEqual(HeatOutbox.pending(in: directory, files: files).count, 3)
            XCTAssertEqual(try sentMarks(in: directory).count, 1_100)
        }
    }

    func testCoalescingKeepsEveryMark() throws {
        try withDirectory { directory in
            var buffer = HeatMarkBuffer()
            for index in 0..<30 { buffer.add(subsystem: index.isMultiple(of: 2) ? "transcription" : "mirror_export", state: index % 4 < 2 ? "start" : "stop", at: now.addingTimeInterval(Double(index))) }
            let marks = buffer.take()
            XCTAssertTrue(buffer.isEmpty)
            let data = try XCTUnwrap(HeatOutbox.envelope(kind: "mark", payload: ["marks": marks], build: "1", at: now))
            HeatOutbox.write(data, to: directory, files: files)
            XCTAssertEqual(HeatOutbox.pending(in: directory, files: files).count, 1)
            XCTAssertEqual(try sentMarks(in: directory).count, 30)
        }
    }

    func testCompactionKeepsEveryMarkInOrderAndSplitsAtTheFileLimit() throws {
        try withDirectory { directory in
            let total = HeatOutbox.marksPerFile + 120
            for index in 0..<total { try legacyMark(in: directory, subsystem: "transcription", at: index) }
            // A metric file is left alone.
            let metric = try XCTUnwrap(HeatOutbox.envelope(kind: "metric", payload: ["a": 1], build: "1", at: now))
            HeatOutbox.write(metric, to: directory, files: files)

            XCTAssertEqual(HeatOutbox.compact(in: directory, files: files), total)
            let pending = HeatOutbox.pending(in: directory, files: files)
            XCTAssertEqual(pending.count, 3)
            let stamps = try sentMarks(in: directory).compactMap { ($0["timestamp"] as? NSNumber)?.int64Value }
            XCTAssertEqual(stamps.count, total)
            XCTAssertEqual(Set(stamps).count, total)
            XCTAssertEqual(stamps.sorted(), stamps)
        }
    }

    func testMarksCarryNoTextBeyondTheirThreeFields() throws {
        try withDirectory { directory in
            var buffer = HeatMarkBuffer()
            buffer.add(subsystem: "transcription", state: "start", at: now)
            let data = try XCTUnwrap(HeatOutbox.envelope(kind: "mark", payload: ["marks": buffer.take()], build: "1", at: now))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["kind", "recorded_at", "build", "payload"])
            let marks = try XCTUnwrap((object["payload"] as? [String: Any])?["marks"] as? [[String: Any]])
            for mark in marks { XCTAssertEqual(Set(mark.keys), ["timestamp", "subsystem", "state"]) }
        }
    }

    private actor Sent {
        private(set) var bodies: [Data] = []
        func add(_ body: Data) { bodies.append(body) }
    }

    private func sentMarks(in directory: URL) throws -> [[String: Any]] {
        try HeatOutbox.pending(in: directory, files: files).flatMap { url -> [[String: Any]] in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            guard object["kind"] as? String == "mark" else { return [] }
            return try XCTUnwrap((object["payload"] as? [String: Any])?["marks"] as? [[String: Any]])
        }
    }

    /// The one-mark file older builds wrote.
    private func legacyMark(in directory: URL, subsystem: String, at index: Int) throws {
        let date = now.addingTimeInterval(Double(index))
        let mark: [String: Any] = ["timestamp": HeatOutbox.timestamp(date), "subsystem": subsystem, "state": "start"]
        let data = try XCTUnwrap(HeatOutbox.envelope(kind: "mark", payload: mark, build: "1", at: date))
        let url = try XCTUnwrap(HeatOutbox.write(data, to: directory, files: files, at: date))
        try files.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func withDirectoryAsync(_ body: (URL) async throws -> Void) async throws {
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        try await body(directory)
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        try body(directory)
    }

    private func entry(in directory: URL, modified: Date) throws -> URL {
        let file = directory.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{}".utf8).write(to: file)
        try files.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }
}
