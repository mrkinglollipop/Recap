import XCTest
import GRDB
import SwiftUI
import UIKit
@testable import Recap

final class ImportStoreTests: XCTestCase {
    private func commit(_ f: ImportFixture, text: String = "Mark: Bring the garden forms.\n\nAlex: I will bring them.", hash: String = "text-hash", control: ImportControl = ImportControl()) throws -> OutsideImport {
        let parsed = try TranscriptParser.parse(pastedText: text)
        return try ImportStore(repository: f.repository, now: { f.now }).commitText(parsed, ownerSpeaker: "Mark", confirmedTime: f.now,
            door: "paste", contentHash: hash, bytes: text.utf8.count, control: control)
    }
    func testCommitWritesCompleteTextImportAndSpeakerRename() throws {
        let f = try ImportFixture(), row = try commit(f)
        try f.storage.database.queue.read { db in
            let imported = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM outside_import"))
            XCTAssertEqual(imported["kind"] as String, "text")
            XCTAssertEqual(imported["state"] as String, "ready")
            XCTAssertEqual(imported["format"] as String, "paste")
            XCTAssertEqual(imported["timing"] as String, "estimated")
            XCTAssertEqual(imported["parser_version"] as Int, TranscriptParser.parserVersion)
            XCTAssertEqual(imported["bytes"] as Int, "Mark: Bring the garden forms.\n\nAlex: I will bring them.".utf8.count)
            XCTAssertNil(imported["duration_ms"] as Int64?)
            let segment = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM segment"))
            XCTAssertEqual(segment["kind"] as String, "text")
            XCTAssertEqual(segment["import_id"] as Int64, row.id)
            XCTAssertNil(segment["audio_path"] as String?)
            XCTAssertEqual(segment["end_time"] as Double, f.now.timeIntervalSince1970)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_run WHERE state='current' AND finished_at IS NOT NULL AND pieces=2"), 1)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT text FROM transcript_chunk ORDER BY id"), ["Me: Bring the garden forms.", "Alex: I will bring them."])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM transcript_chunk WHERE engine='text-import' AND run_id IS NOT NULL AND engine_id IS NOT NULL"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT sealed FROM transcription_progress"), 1)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT kind FROM transcript_change"), ["added"])
            let payload = try XCTUnwrap(String.fetchOne(db, sql: "SELECT payload FROM owner_action WHERE kind='import' AND replayed_at IS NOT NULL"))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "text")
            XCTAssertEqual(json["uid"] as? String, row.uid)
            XCTAssertEqual((json["segment_uids"] as? [String])?.count, 1)
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [])
        }
    }
    func testTimedImportDropsOnlyCuesOverlappingForgottenTime() throws {
        let f = try ImportFixture()
        let start = f.now.addingTimeInterval(-60)
        let ms = Int64(start.timeIntervalSince1970 * 1000)
        try f.forgotten(start: ms + 2_000, end: ms + 5_000)
        let file = """
            WEBVTT

            00:00:00.000 --> 00:00:02.000
            Nora: Keep the beginning.

            00:00:03.000 --> 00:00:04.000
            Dana: Leave these words forgotten.

            00:00:05.000 --> 00:00:06.000
            Nora: Keep the ending.
            """
        let parsed = try TranscriptParser.parse(fileData: Data(file.utf8), fileExtension: "vtt")

        let row = try ImportStore(repository: f.repository, now: { f.now }).commitText(parsed,
            confirmedTime: start, door: "picker", contentHash: "vtt", bytes: file.utf8.count)

        let saved = try f.storage.database.queue.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.text FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                WHERE s.import_id=? ORDER BY t.start_time
                """, arguments: [row.id])
        }
        XCTAssertEqual(saved, ["Nora: Keep the beginning.", "Nora: Keep the ending."])
    }

    func testTimedImportWithNothingLeftIsRefusedButUntimedTextStaysExempt() throws {
        let f = try ImportFixture()
        let start = f.now.addingTimeInterval(-60)
        let ms = Int64(start.timeIntervalSince1970 * 1000)
        try f.forgotten(start: ms, end: ms + 10_000)
        let file = "1\n00:00:01,000 --> 00:00:03,000\nWords in the forgotten range."
        let timed = try TranscriptParser.parse(fileData: Data(file.utf8), fileExtension: "srt")
        let store = ImportStore(repository: f.repository, now: { f.now })

        XCTAssertThrowsError(try store.commitText(timed, confirmedTime: start, door: "picker",
                                                   contentHash: "srt", bytes: file.utf8.count)) {
            XCTAssertEqual($0 as? ImportTextError, .nothingToImport)
        }
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE kind='import'"), 0)

        let text = "These words have no times."
        let untimed = try TranscriptParser.parse(pastedText: text)
        try store.commitText(untimed, confirmedTime: start.addingTimeInterval(8), door: "paste", contentHash: "paste", bytes: text.utf8.count)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE text='These words have no times.'"), 1)
    }

    func testJournalFailureRollsBackEveryRow() throws {
        let f = try ImportFixture()
        try f.storage.database.queue.write { try $0.execute(sql: "CREATE TRIGGER refuse_import_journal BEFORE INSERT ON owner_action BEGIN SELECT RAISE(ABORT,'test journal failure'); END") }
        XCTAssertThrowsError(try commit(f))
        for table in ["outside_import", "segment", "transcript_run", "transcript_chunk", "transcription_progress", "transcript_change", "owner_action"] {
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM \(table)"), 0, table)
        }
    }
    func testDrainMakesOneClosedConversationAndOneImportJobAndIsIdempotent() throws {
        let f = try ImportFixture(), row = try commit(f)
        let builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database), coverage: { _ in nil },
            now: { Int64(f.now.timeIntervalSince1970 * 1000) }, settings: { .init(provider: "xai", model: "grok-4.7", effort: "low") })
        try builder.drain()
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE import_id=\(row.id) AND state='closed' AND place_id IS NULL"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job WHERE kind='extract' AND reason='import' AND route='live' AND desired=1"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_change"), 0)
        let before = try f.storage.database.queue.read { db in try Row.fetchAll(db, sql: "SELECT * FROM conversation").map(\.description) + Row.fetchAll(db, sql: "SELECT * FROM job").map(\.description) }
        try builder.drain()
        let after = try f.storage.database.queue.read { db in try Row.fetchAll(db, sql: "SELECT * FROM conversation").map(\.description) + Row.fetchAll(db, sql: "SELECT * FROM job").map(\.description) }
        XCTAssertEqual(after, before)
    }
    func testSameHashRefusedUnlessOwnerAddsAgain() throws {
        let f = try ImportFixture(), row = try commit(f)
        XCTAssertEqual(try f.placement.duplicate(hash: "text-hash")?.id, row.id)
        XCTAssertThrowsError(try commit(f)) { XCTAssertEqual(($0 as? OutsideImportError)?.errorDescription, OutsideImportError.busy.errorDescription) }
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 1)
        let parsed = try TranscriptParser.parse(pastedText: "Second copy")
        try ImportStore(repository: f.repository, now: { f.now }).commitText(parsed, confirmedTime: f.now, door: "paste", contentHash: "text-hash", bytes: 11, allowDuplicate: true)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 2)
    }
    func testCancelBeforeTransactionAddsNothing() throws {
        let f = try ImportFixture(), control = ImportControl()
        control.cancel()
        XCTAssertThrowsError(try commit(f, control: control))
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM segment"), 0)
    }
    func testCancelWhileWaitingForDatabaseWriterAddsNothing() throws {
        let f = try ImportFixture(), control = ImportControl()
        let writerStarted = DispatchSemaphore(value: 0), releaseWriter = DispatchSemaphore(value: 0)
        let blockerDone = expectation(description: "blocking writer released")
        DispatchQueue.global().async {
            defer { blockerDone.fulfill() }
            do {
                try f.storage.database.queue.write { _ in
                    writerStarted.signal()
                    _ = releaseWriter.wait(timeout: .now() + 3)
                }
            } catch { XCTFail("blocking writer failed: \(error)") }
        }
        XCTAssertEqual(writerStarted.wait(timeout: .now() + 2), .success)
        let commitStarted = DispatchSemaphore(value: 0), commitDone = expectation(description: "queued import cancelled")
        DispatchQueue.global().async {
            defer { commitDone.fulfill() }
            commitStarted.signal()
            do {
                _ = try self.commit(f, control: control)
                XCTFail("A cancelled queued import committed")
            } catch OutsideImportError.cancelled { }
            catch { XCTFail("Expected cancellation, got \(error)") }
        }
        XCTAssertEqual(commitStarted.wait(timeout: .now() + 2), .success)
        Thread.sleep(forTimeInterval: 0.05)
        let cancelDone = expectation(description: "Cancel responds while writer is busy")
        DispatchQueue.global().async { control.cancel(); cancelDone.fulfill() }
        wait(for: [cancelDone], timeout: 1)
        releaseWriter.signal()
        wait(for: [blockerDone, commitDone], timeout: 3)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM segment"), 0)
    }
    @MainActor private func waitFor(_ model: ImportsModel, _ screen: ImportsModel.Screen) async throws {
        for _ in 0..<200 {
            if model.screen == screen { return }
            if model.screen == .failed { XCTFail(model.failure); return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Import did not reach \(screen); got \(String(describing: model.screen))")
    }
    @MainActor func testFileTypesAndPasteReachCommitThroughModel() async throws {
        let f = try ImportFixture()
        let cases = [("txt", "Plain text from Files."), ("vtt", "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nA VTT passage."),
                     ("srt", "1\n00:00:00,000 --> 00:00:02,000\nAn SRT passage."), ("md", "---\ndate: 2026-01-03T10:00:00Z\n---\n# Markdown passage")]
        for (ext, value) in cases {
            let model = ImportsModel(placement: f.placement); model.ready = true
            let url = f.base.appendingPathComponent("transcript.\(ext)")
            try Data(value.utf8).write(to: url)
            XCTAssertTrue(ImportsModel.isTextFile(url))
            model.pick(url)
            try await waitFor(model, .check)
            XCTAssertNotNil(model.text); XCTAssertTrue(model.canAdd)
            model.add(); try await waitFor(model, .added)
        }
        let model = ImportsModel(placement: f.placement); model.ready = true
        model.paste("Pasted passage."); try await waitFor(model, .check)
        XCTAssertTrue(model.estimatedText)
        model.add(); try await waitFor(model, .added)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE kind='text' AND state='ready'"), 5)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE door='paste'"), 1)
    }
    @MainActor func testOwnerPreselectionRenameNoneAndProgressCancel() async throws {
        let f = try ImportFixture()
        try await f.storage.database.queue.write { try $0.execute(sql: "INSERT INTO profile(id,uid,display_name,color,created_at,key_id) VALUES(1,'test-profile','mark','blue',0,1)") }
        let model = ImportsModel(placement: f.placement); model.ready = true
        model.paste("Mark: One sentence.\n\nAlex: Another sentence.")
        try await waitFor(model, .check)
        XCTAssertEqual(model.ownerSpeaker, "Mark")
        model.add(); try await waitFor(model, .added)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE text='Me: One sentence.'"), 1)
        model.paste("Mark: Keep this name.\n\nAlex: Keep mine too.")
        try await waitFor(model, .check)
        model.ownerSpeaker = nil; model.add(); try await waitFor(model, .added)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE text='Mark: Keep this name.'"), 1)
        model.paste("Cancel this passage."); try await waitFor(model, .check)
        model.add(); model.cancel()
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(model.screen)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 2)
    }
    @MainActor func testDateOnlyFrontMatterWaitsForAnOwnerTime() async throws {
        let f = try ImportFixture(), model = ImportsModel(placement: f.placement)
        model.ready = true
        model.paste("---\ndate: 2026-01-03\n---\nA dated transcript.")
        try await waitFor(model, .check)
        XCTAssertTrue(model.pickerOpen)
        XCTAssertEqual(Calendar.current.component(.day, from: model.pickerDraft), 3)
        XCTAssertFalse(model.canAdd, "A prefilled day must not silently import as today")
        let chosen = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 3, hour: 12, minute: 30)))
        model.chooseTime(chosen)
        XCTAssertTrue(model.canAdd)
        model.add(); try await waitFor(model, .added)
        XCTAssertEqual(try f.scalar("SELECT recorded_at FROM outside_import"), Int64((chosen.timeIntervalSince1970 * 1000).rounded()))
    }
    @MainActor func testOpenInTextUsesSamePathAndParseErrorUsesMessage() async throws {
        let f = try ImportFixture(), model = ImportsModel(placement: f.placement)
        model.ready = true
        let url = f.base.appendingPathComponent("external.md")
        try Data("# Open from Files".utf8).write(to: url)
        let router = ImportURLRouter(model: { model }, sample: { false })
        XCTAssertTrue(router.open(url, openInPlace: true))
        try await waitFor(model, .check)
        model.add(); try await waitFor(model, .added)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE door='open_in' AND format='markdown'"), 1)
        model.paste("")
        for _ in 0..<200 {
            if model.screen == .failed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.screen, .failed)
        XCTAssertEqual(model.failure, ImportTextError.nothingToImport.message)
    }
}
