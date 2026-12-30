import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class AskLocalActionsTests: XCTestCase {
    final class Fixture {
        let imports: ImportFixture
        let store: AskStore
        let exchange: AskService.ExchangeID
        var clock: Int64
        var actions: AskLocalActions { .init(database: imports.storage.database, repository: imports.repository, temporaryRoot: imports.temporary, timeZone: TimeZone(secondsFromGMT: 0)!, now: { self.clock }) }
        init(attachments: [AskAttachment] = []) throws {
            let f = try ImportFixture(); imports = f
            store = AskStore(database: f.storage.database)
            clock = Int64(f.now.timeIntervalSince1970 * 1000)
            exchange = try f.storage.database.queue.write { db in
                let value = try AskStore(database: f.storage.database).beginExchange(db, threadID: nil, question: "Import selected file", scope: .everything, scopeLabel: "", attachments: attachments)
                return .init(threadID: value.threadID, id: value.exchangeID, uid: value.exchangeUID)
            }
        }
        func saved(_ uid: String) throws -> AskAction { try XCTUnwrap(AskActionStore(database: imports.storage.database).action(uid: uid)) }
        func file(_ bytes: Data = Data([0, 255, 1, 0, 128])) throws -> String {
            try actions.proposeFile(.init(kind: "file", title: "Original bytes", spec: "", format: "bin", filename: "original.bin", bytes: bytes, sources: []), exchangeID: exchange.id, exchangeUID: exchange.uid)
        }
        func plan(_ kind: AskLocalAction, _ args: [String: String]) throws -> String { try actions.propose(kind, arguments: args, exchangeID: exchange.id, exchangeUID: exchange.uid) }
        func selected(_ attachment: AskAttachment) throws {
            try imports.storage.database.queue.write { db in
                try db.execute(sql: "INSERT INTO ask_attachment(exchange_id,position,uid,name,mime_type,bytes) VALUES(?,0,?,?,?,?)", arguments: [exchange.id, attachment.id, attachment.name, attachment.mimeType, attachment.bytes])
            }
        }
        func placed(_ attachment: AskAttachment, duplicate: String = "refuse", time: String = "unknown") throws -> String {
            try plan(.placeImport, ["attachment_id": attachment.id, "time": time, "duplicate": duplicate])
        }
        func madeUID(_ action: String) throws -> String { try XCTUnwrap(AskLocalPlan.decode(saved(action)).fileUID) }
    }
    static let pasted = AskAttachment(name: "Pasted transcript.txt", mimeType: "text/plain", bytes: Data("Alex: Preserve these exact words.\n\nMatt: And these.".utf8))
    func testRegistryAppendsSchemasAndAllAreWrites() {
        for kind in AskLocalAction.allCases {
            XCTAssertEqual(AskTools.definitions.filter { $0.name == kind.rawValue }.count, 1)
            XCTAssertTrue(AskTools.writes(kind.rawValue))
            XCTAssertEqual(kind.definition.parameters["additionalProperties"], .bool(false))
        }
    }
    func testCancelledFilePlanWritesNoFileAndCannotApply() throws {
        let f = try Fixture(), uid = try f.file()
        XCTAssertTrue(try f.store.madeItems().isEmpty)
        try AskActionStore(database: f.imports.storage.database).finish(uid: uid, state: "cancelled")
        try f.actions.apply(uid: uid)
        XCTAssertTrue(try f.store.madeItems().isEmpty)
        XCTAssertEqual(try f.saved(uid).target, "{}")
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM owner_action"), 0)
    }
    func testCreateAppliesOnceRelaunchAndUndoKeepsBytesUntilExpiry() throws {
        let f = try Fixture(), uid = try f.file()
        try f.actions.apply(uid: uid); try f.actions.apply(uid: uid)
        XCTAssertEqual(try f.store.madeItems().count, 1)
        let fileUID = try f.madeUID(uid)
        let original = try XCTUnwrap(f.store.madeItem(uid: fileUID))
        XCTAssertEqual(original.content, Data([0,255,1,0,128]))
        let reloaded = f.actions
        try reloaded.undo(uid: uid); try reloaded.undo(uid: uid)
        XCTAssertTrue(try f.store.madeItems().isEmpty)
        XCTAssertEqual(try f.saved(uid).state, "undone")
        XCTAssertEqual(try f.imports.storage.database.queue.read { try Data.fetchOne($0, sql: "SELECT content FROM made_item WHERE uid=?", arguments: [fileUID]) }, original.content)
        f.clock += AskLocalActions.undoMilliseconds + 1
        try f.actions.expireFiles()
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM made_item"), 0)
        XCTAssertEqual(try f.store.pendingPurges().count, 2)
    }
    func testRenameThenUndoRestoresExactPriorRowIncludingRenamedAtAndBlob() throws {
        let f = try Fixture(), creation = try f.file()
        try f.actions.apply(uid: creation)
        let uid = try f.madeUID(creation), before = try XCTUnwrap(f.store.madeItem(uid: uid))
        let rename = try f.plan(.renameFile, ["file_uid": uid, "title": "New name"])
        XCTAssertEqual(try f.store.madeItem(uid: uid), before)
        try f.actions.apply(uid: rename); try f.actions.apply(uid: rename)
        XCTAssertEqual(try f.store.madeItem(uid: uid)?.title, "New name")
        try f.actions.undo(uid: rename)
        XCTAssertEqual(try f.store.madeItem(uid: uid), before)
    }
    func testDeleteRetainsRenderedOriginalAndUndoIsBytePreservingAfterRelaunch() async throws {
        let f = try Fixture(), creation = try f.file()
        try f.actions.apply(uid: creation)
        let uid = try f.madeUID(creation), before = try XCTUnwrap(f.store.madeItem(uid: uid))
        let files = MadeFiles(root: f.imports.repository.root, temporaryDirectory: f.imports.temporary, database: f.imports.storage.database, renderers: await .live())
        let url = try await files.file(uid: uid, format: .original), bytes = try Data(contentsOf: url)
        let deletion = try f.plan(.deleteFile, ["file_uid": uid])
        try f.actions.apply(uid: deletion); try f.actions.apply(uid: deletion)
        XCTAssertNil(try f.store.madeItem(uid: uid)); XCTAssertTrue(try f.store.pendingPurges().isEmpty)
        XCTAssertTrue(MadeSweep.sweep(root: f.imports.repository.root, temporaryDirectory: f.imports.temporary, database: f.imports.storage.database))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let reopened = try RecapDatabase(path: f.imports.repository.root.appendingPathComponent("recap.sqlite").path)
        defer { try? reopened.queue.close() }
        let reloaded = AskLocalActions(database: reopened, now: { f.clock })
        try reloaded.undo(uid: deletion)
        XCTAssertEqual(try f.store.madeItem(uid: uid), before)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testFilePlanRefusesChangedAndVanishedTargetsAndUndoKeepsNewerEdit() throws {
        let f = try Fixture(), creation = try f.file()
        try f.actions.apply(uid: creation)
        let uid = try f.madeUID(creation)
        let rename = try f.plan(.renameFile, ["file_uid": uid, "title": "Planned"])
        _ = try f.store.rename(uid: uid, title: "Owner's newer name")
        XCTAssertThrowsError(try f.actions.apply(uid: rename))
        XCTAssertEqual(try f.store.madeItem(uid: uid)?.title, "Owner's newer name")
        let deletion = try f.plan(.deleteFile, ["file_uid": uid])
        try f.store.delete(uid: uid)
        XCTAssertThrowsError(try f.actions.apply(uid: deletion))
        let second = try f.file(); try f.actions.apply(uid: second)
        let secondUID = try f.madeUID(second)
        _ = try f.store.rename(uid: secondUID, title: "Keep this edit")
        XCTAssertThrowsError(try f.actions.undo(uid: second))
        XCTAssertEqual(try f.store.madeItem(uid: secondUID)?.title, "Keep this edit")
    }
    func testCancelAndCancelledControlImportWriteNoDomainRows() throws {
        let f = try Fixture(attachments: [Self.pasted]), uid = try f.placed(Self.pasted)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 0)
        let control = ImportControl(); control.cancel()
        XCTAssertThrowsError(try f.actions.apply(uid: uid, control: control))
        try AskActionStore(database: f.imports.storage.database).finish(uid: uid, state: "cancelled")
        try f.actions.apply(uid: uid)
        for table in ["outside_import", "segment", "transcript_chunk", "owner_action"] { XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM \(table)"), 0, table) }
    }
    func testSelectedTextImportAppliesOnceUnknownTimeAndUndoPreservesSelectedBytes() throws {
        let f = try Fixture(attachments: [Self.pasted]), uid = try f.placed(Self.pasted)
        try f.actions.apply(uid: uid); try f.actions.apply(uid: uid)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import WHERE kind='text' AND time_known=0 AND local_only=1"), 1)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM segment"), 1)
        // The ordinary builder may run in the background; local placement must queue zero sends.
        try ConversationBuilder(store: ProcessingStore(database: f.imports.storage.database), coverage: { _ in nil }, now: { f.clock }, settings: { .init(provider: "anthropic", model: "fixture", effort: "low") }).drain()
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM job"), 0)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM conversation"), 1)
        try f.actions.undo(uid: uid)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 0)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM segment"), 0)
        XCTAssertEqual(try f.imports.storage.database.queue.read { try f.store.attachments($0, exchangeID: f.exchange.id).first?.bytes }, Self.pasted.bytes)
    }
    func testDuplicateNeedsItsOwnExplicitPlanAndStaleDuplicateRefuses() throws {
        let f = try Fixture(attachments: [Self.pasted]), first = try f.placed(Self.pasted), stale = try f.placed(Self.pasted)
        try f.actions.apply(uid: first)
        XCTAssertThrowsError(try f.actions.apply(uid: stale))
        XCTAssertThrowsError(try f.placed(Self.pasted))
        let another = try f.placed(Self.pasted, duplicate: "add_again")
        XCTAssertTrue(try f.saved(another).detail.contains("Add another copy"))
        try f.actions.apply(uid: another)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 2)
    }
    func testImportCannotUseModelTextPathOrAnAttachmentFromAnotherThread() throws {
        let f = try Fixture()
        XCTAssertThrowsError(try f.plan(.placeImport, ["attachment_id": "/tmp/model.txt", "time": "unknown", "duplicate": "refuse"]))
        let other = try f.imports.storage.database.queue.write { db in try f.store.beginExchange(db, threadID: nil, question: "Other", scope: .everything, scopeLabel: "", attachments: [Self.pasted]) }
        XCTAssertNotEqual(other.threadID, f.exchange.threadID)
        XCTAssertThrowsError(try f.placed(Self.pasted))
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 0)
    }
    func testChangedSelectedInputRefusesAndMissingImportUndoRefuses() throws {
        let f = try Fixture(attachments: [Self.pasted]), uid = try f.placed(Self.pasted)
        try f.imports.storage.database.queue.write { try $0.execute(sql: "UPDATE ask_attachment SET bytes=?", arguments: [Data("Changed".utf8)]) }
        XCTAssertThrowsError(try f.actions.apply(uid: uid))
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 0)
        try f.imports.storage.database.queue.write { try $0.execute(sql: "UPDATE ask_attachment SET bytes=?", arguments: [Self.pasted.bytes]) }
        try f.actions.apply(uid: uid)
        try f.imports.storage.database.queue.write { try $0.execute(sql: "UPDATE transcript_chunk SET text='Owner changed this'") }
        XCTAssertThrowsError(try f.actions.undo(uid: uid))
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 1)
    }
    func testTextFileTimeAndReceiptRecoveryNeverImportTwice() throws {
        let file = AskAttachment(name: "captions.vtt", mimeType: "text/vtt", bytes: Data("WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nSelected caption\n".utf8))
        let f = try Fixture(attachments: [file]), uid = try f.placed(file, time: "2026-01-03T10:00")
        var plan = try AskLocalPlan.decode(f.saved(uid)); plan.undoUntil = f.clock + AskLocalActions.undoMilliseconds
        // Crash after text's atomic placement but before its card receipt finishes.
        try f.imports.storage.database.queue.write { try $0.execute(sql: "UPDATE ask_action SET state='running',target=? WHERE uid=?", arguments: [try plan.encoded, uid]) }
        _ = try ImportStore(repository: f.imports.repository, now: { f.imports.now }).commitText(TranscriptParser.parse(fileData: file.bytes, fileExtension: "vtt"), confirmedTime: Date(timeIntervalSince1970: Double(plan.confirmedTime!)/1000), door: "picker", contentHash: plan.attachmentHash!, bytes: file.bytes.count, placementUID: plan.importUID, localOnly: true)
        let reopened = try RecapDatabase(path: f.imports.repository.root.appendingPathComponent("recap.sqlite").path)
        defer { try? reopened.queue.close() }
        let repository = try TranscriptRepository(database: reopened, root: f.imports.repository.root, rewriteAfterCommit: false)
        let reloaded = AskLocalActions(database: reopened, repository: repository, temporaryRoot: f.imports.temporary, now: { f.clock })
        try reloaded.recoverImports(); try reloaded.recoverImports(); try reloaded.apply(uid: uid)
        XCTAssertEqual(try f.saved(uid).state, "added")
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 1)
        XCTAssertEqual(try f.imports.scalar("SELECT time_known FROM outside_import"), 1)
        try f.actions.undo(uid: uid)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 0)
    }
    func testAudioPlacementUsesDomainRecoveryAndUndoKeepsSourceBytes() throws {
        let f = try Fixture(), source = try f.imports.source(), bytes = try Data(contentsOf: source)
        let file = AskAttachment(name: "selected.wav", mimeType: "audio/wav", bytes: bytes)
        try f.selected(file)
        let uid = try f.placed(file)
        try f.actions.apply(uid: uid); try f.actions.apply(uid: uid)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import WHERE kind='audio' AND local_only=1"), 1)
        try f.actions.recoverImports()
        XCTAssertTrue(try f.imports.repository.segments().isEmpty, "A local placement must never enter draft transcription")
        XCTAssertFalse(try f.imports.repository.hasPendingAudio())
        try f.actions.undo(uid: uid)
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import"), 0)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try f.imports.storage.database.queue.read { try f.store.attachments($0, exchangeID: f.exchange.id).first?.bytes }, bytes)
    }
    /// aska8-audit: an Ask-placed recording was inert forever (never transcribed, no door to start it).
    /// It waits, marked, in Imports until the owner starts it there, then joins the ordinary pipeline.
    func testLocalAudioWaitsOutsideRecapsUntilOwnerStartsItInImports() throws {
        let f = try Fixture(), source = try f.imports.source()
        let file = AskAttachment(name: "meeting.wav", mimeType: "audio/wav", bytes: try Data(contentsOf: source))
        try f.selected(file)
        let uid = try f.placed(file)
        try f.actions.apply(uid: uid)
        let builder = ConversationBuilder(store: ProcessingStore(database: f.imports.storage.database), coverage: { _ in nil }, now: { f.clock }, settings: { .init(provider: "anthropic", model: "fixture", effort: "low") })
        try builder.drain()
        let row = try XCTUnwrap(f.imports.placement.imports().first)
        XCTAssertTrue(row.localOnly)
        XCTAssertFalse(try f.imports.repository.recapConversations().contains { $0.importID == row.id })
        XCTAssertFalse(try f.imports.repository.hasPendingAudio())
        // The owner's tap in Imports is the processing door.
        try ImportStore(repository: f.imports.repository).startProcessing(id: row.id)
        XCTAssertFalse(try XCTUnwrap(f.imports.placement.imports().first).localOnly)
        XCTAssertTrue(try f.imports.repository.hasPendingAudio())
        XCTAssertThrowsError(try f.actions.undo(uid: uid), "Processing started; undo must not discard it")
    }
    func testLocalTextGetsItsRecapOnlyAfterOwnerStartsItInImports() throws {
        let f = try Fixture(attachments: [Self.pasted]), uid = try f.placed(Self.pasted)
        try f.actions.apply(uid: uid)
        let builder = ConversationBuilder(store: ProcessingStore(database: f.imports.storage.database), coverage: { _ in nil }, now: { f.clock }, settings: { .init(provider: "anthropic", model: "fixture", effort: "low") })
        try builder.drain()
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM job"), 0)
        let row = try XCTUnwrap(f.imports.placement.imports().first)
        try ImportStore(repository: f.imports.repository).startProcessing(id: row.id)
        try ImportStore(repository: f.imports.repository).startProcessing(id: row.id)
        try builder.drain()
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM job WHERE kind='extract' AND desired=1"), 1)
    }
    func testAudioCrashAfterRenameRecoversReceiptWithoutDuplicatingPlacement() throws {
        enum Crash: Error { case afterRename }
        let f = try Fixture(), source = try f.imports.source()
        let file = AskAttachment(name: "crash.wav", mimeType: "audio/wav", bytes: try Data(contentsOf: source))
        try f.selected(file)
        let uid = try f.placed(file)
        var plan = try AskLocalPlan.decode(f.saved(uid)); plan.undoUntil = f.clock + AskLocalActions.undoMilliseconds
        try f.imports.storage.database.queue.write { try $0.execute(sql: "UPDATE ask_action SET state='running',target=? WHERE uid=?", arguments: [try plan.encoded, uid]) }
        let session = f.imports.session(source), probe = try OutsideAudioReader.probe(session, now: f.imports.now)
        XCTAssertThrowsError(try f.imports.makePlacement { if $0 == .renamed { throw Crash.afterRename } }.add(session: session, probe: probe, hash: plan.attachmentHash!, evidence: nil, control: ImportControl(), capacity: { 100_000_000_000 }, placementUID: plan.importUID, localOnly: true)) { XCTAssertTrue($0 is PlacedImportNeedsRecovery) }
        try f.actions.recoverImports(); try f.actions.recoverImports(); try f.actions.apply(uid: uid)
        XCTAssertEqual(try f.saved(uid).state, "added")
        XCTAssertEqual(try f.imports.scalar("SELECT count(*) FROM outside_import WHERE state='ready' AND local_only=1"), 1)
        try f.actions.undo(uid: uid)
        XCTAssertEqual(try Data(contentsOf: source), file.bytes)
    }
    // Match SOASettingsRenderTests' fixed-size child host: the scene's physical geometry must not
    // clip controls when capturing the other Duo pose.
    @MainActor private static func hostCard<V: View>(_ root: V, size: CGSize, body: (UIView) async throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = size.width > 700 ? .regular : .compact
        let host = UIHostingController(rootView: root.frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        try await body(host.view)
    }
    private static func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
    @MainActor func testEveryNewActionCardRendersBeforeAfterAndControls() async throws {
        let f = try Fixture(attachments: [Self.pasted]), create = try f.file()
        try f.actions.apply(uid: create)
        let fileUID = try f.madeUID(create)
        let pendingCreate = try f.file()
        let rename = try f.plan(.renameFile, ["file_uid": fileUID, "title": "Renamed file"])
        let deletion = try f.plan(.deleteFile, ["file_uid": fileUID])
        let imported = try f.placed(Self.pasted)
        let defaults = try AccountSettings(database: f.imports.storage.database)
        let model = AskCoordinator(database: f.imports.storage.database, service: nil, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ASKA8-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for uid in [pendingCreate, rename, deletion, imported] {
            let action = try f.saved(uid), kind = try XCTUnwrap(AskLocalAction(rawValue: action.kind))
            for (pose, size, type) in [("folded-largest", CGSize(width: 466, height: 678), DynamicTypeSize.accessibility5), ("unfolded", CGSize(width: 951, height: 669), .large)] {
                let root = ScrollView { AskActionCard(action: action, model: model).padding(16) }.frame(width: size.width, height: size.height).ignoresSafeArea().id(kind.rawValue + pose).environment(\.dynamicTypeSize, type).preferredColorScheme(.dark)
                try await Self.hostCard(root, size: size) { view in
                    try await Task.sleep(for: .milliseconds(200))
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.label.contains("Before:") && $0.label.contains("After:") })
                    XCTAssertTrue(nodes.contains { $0.label == kind.button && $0.isButton })
                    XCTAssertTrue(nodes.contains { $0.label == "Cancel" && $0.isButton })
                    let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(kind.rawValue + "-" + pose + ".png"))
                    for scroll in Self.scrollViews(view) where scroll.contentSize.height > scroll.bounds.height {
                        scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false)
                    }
                    view.window?.layoutIfNeeded()
                    view.layoutIfNeeded()
                    CATransaction.flush()
                    try await Task.sleep(for: .milliseconds(500))
                    let tree = LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
                    try tree.write(to: folder.appendingPathComponent(kind.rawValue + "-" + pose + "-tree.txt"), atomically: true, encoding: .utf8)
                    let bottom = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
                    try XCTUnwrap(bottom.pngData()).write(to: folder.appendingPathComponent(kind.rawValue + "-" + pose + "-bottom.png"))
                    for label in [kind.button, "Cancel"] {
                        let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label && $0.isButton })
                        let frame = view.convert(node.object.accessibilityFrame, from: view.window!.screen.coordinateSpace)
                        XCTAssertTrue(view.bounds.contains(frame), "\(label): \(frame)")
                    }
                }
            }
        }
    }
}
