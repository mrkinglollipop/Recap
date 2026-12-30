import XCTest
import GRDB
@testable import Recap

/// Organize part 1: colour tags and colour auto-filing. A folder's colour membership is derived, so these check that it
/// follows every tag, untag and recolour at once with nothing to clean up afterwards.
final class ColorTagsTests: XCTestCase {
    // MARK: - Pure decisions

    private func index(folders: [FilingIndex.Folder], filed: [(Int64, Int64)] = [], tags: [(Int64, ColorTag)] = [],
                       names: [ColorTag: String] = [:]) -> FilingIndex {
        FilingIndex(folders: folders, filed: filed.map { (folder: $0.0, conversation: $0.1) },
                    tags: tags.map { (conversation: $0.0, tag: $0.1) }, names: TagNames(names))
    }
    private func folder(_ id: Int64, _ name: String, _ color: ColorTag? = nil, created: Int64 = 0, filedAt: Int64? = nil) -> FilingIndex.Folder {
        FilingIndex.Folder(id: id, name: name, color: color, createdAt: created, lastFiledAt: filedAt)
    }

    func testDerivedMembershipFollowsTagsAndHandFiling() {
        let work = folder(1, "Work", .red), family = folder(2, "Family")
        let filing = index(folders: [work, family], filed: [(2, 10), (1, 11)], tags: [(10, .red), (11, .red), (12, .blue)])
        XCTAssertEqual(filing.reason(10, in: 1), .tagged(.red))
        XCTAssertEqual(filing.reason(11, in: 1), .both(.red))
        XCTAssertEqual(filing.reason(10, in: 2), .filed)
        XCTAssertNil(filing.reason(12, in: 1))
        XCTAssertEqual(filing.folderIDs(containing: 10), [1, 2])
        XCTAssertFalse(filing.isFiled(12), "a blue tag files nowhere while no folder is blue")
        // Untag: the same input without the tag drops colour membership; hand filing stays.
        let untagged = index(folders: [work, family], filed: [(2, 10), (1, 11)], tags: [(11, .red)])
        XCTAssertFalse(untagged.contains(10, in: 1))
        XCTAssertTrue(untagged.contains(10, in: 2))
        // Recolour the folder: red conversations leave unless filed by hand, blue ones arrive.
        let recoloured = index(folders: [folder(1, "Work", .blue), family], filed: [(2, 10), (1, 11)], tags: [(10, .red), (11, .red), (12, .blue)])
        XCTAssertFalse(recoloured.contains(10, in: 1))
        XCTAssertEqual(recoloured.reason(11, in: 1), .filed)
        XCTAssertEqual(recoloured.reason(12, in: 1), .tagged(.blue))
        // Two folders may share a colour; a conversation of that colour is in both.
        let twoRed = index(folders: [work, folder(3, "Clinic", .red)], tags: [(10, .red)])
        XCTAssertEqual(twoRed.folderIDs(containing: 10), [1, 3])
    }

    func testRowSignalCountsDerivedFoldersAndNamesTagsForVoiceOver() {
        let filing = index(folders: [folder(1, "Work", .red), folder(2, "Family"), folder(3, "House")],
                           filed: [(2, 10), (3, 11)], tags: [(10, .red), (10, .blue), (10, .green), (10, .gray), (12, .orange)],
                           names: [.red: "Work"])
        let row = filing.signal(rows: [10])
        XCTAssertEqual(row.tags, [.red, .green, .blue, .gray], "fixed color order")
        XCTAssertEqual(row.dots, [.red, .green, .blue], "three dots at most")
        XCTAssertEqual(row.folderCount, 2, "Work by color and Family by hand")
        XCTAssertEqual(row.spoken(filing.names), "Tagged Work, Green, Blue and Grey, in 2 folders")
        XCTAssertEqual(filing.signal(rows: [10], excluding: 2).folderCount, 1, "inside a folder its own folder is left out")
        XCTAssertEqual(filing.signal(rows: [11]).spoken(filing.names), "In 1 folder")
        XCTAssertEqual(filing.signal(rows: [12]).spoken(filing.names), "Tagged Orange")
        XCTAssertTrue(filing.signal(rows: [13]).isEmpty)
        XCTAssertNil(filing.signal(rows: [13]).spoken(filing.names), "unfiled, untagged rows say nothing")
        XCTAssertEqual(filing.signal(rows: [10], showTags: false).tags, [], "Show Tags on Rows off hides the dots, not the folder")
        XCTAssertEqual(filing.signal(rows: [12, 11]).folderCount, 1, "a card's parts count together")
    }

    func testNotInAFolderCountsColourMembership() {
        let filing = index(folders: [folder(1, "Work", .red)], filed: [], tags: [(10, .red), (11, .blue)])
        let cards: [[Int64]] = [[10], [11], [12, 13]]
        XCTAssertEqual(filing.notInAFolder(cards) { $0 }, [[11], [12, 13]])
        let filedPart = index(folders: [folder(1, "Work")], filed: [(1, 13)])
        XCTAssertEqual(filedPart.notInAFolder(cards) { $0 }, [[10], [11]], "a card is filed when any part is")
    }

    /// One folded card whose parts differ (one red-tagged, one plain) is in a red folder as one card: the picker shows it
    /// inside (a tap offers removal) and never offers to add, so no hand link is made for the part colour already holds.
    func testPickerForAFoldedCardTreatsAnyPartInsideAsInside() {
        let filing = index(folders: [folder(1, "Work", .red), folder(2, "Family")], filed: [(2, 10)], tags: [(10, .red)])
        let card = filing.picker(forCard: [10, 11])
        XCTAssertEqual(card.count, 1)
        XCTAssertEqual(card.rows.map(\.state), [.all, .all], "one part in is the card in, not partial")
        XCTAssertEqual(card.rows.first { $0.folder.id == 1 }?.onlyByColor, .red, "Work holds it by color alone")
        XCTAssertNil(card.rows.first { $0.folder.id == 2 }?.onlyByColor)
        XCTAssertEqual(filing.picker(for: [10, 11]).rows.first { $0.folder.id == 1 }?.state, .partial(1), "a selection still counts parts")
        let plain = filing.picker(forCard: [11, 12])
        XCTAssertEqual(plain.rows.map(\.state), [.absent, .absent])
    }

    func testPickerForOneAndForABatch() throws {
        let folders = [folder(1, "Work", .red, created: 1, filedAt: 50), folder(2, "Kitchen renovation", created: 2, filedAt: 90),
                       folder(3, "Family", created: 3), folder(4, "Taxes", created: 4)]
        let filing = index(folders: folders, filed: [(2, 10), (3, 10), (2, 11)], tags: [(12, .red)])
        let one = filing.picker(for: [10])
        XCTAssertEqual(one.summary, "In Kitchen renovation and Family")
        XCTAssertEqual(one.rows.map(\.folder.name), ["Kitchen renovation", "Work", "Taxes", "Family"], "recent first, then newest")
        XCTAssertEqual(one.rows.map(\.state), [.all, .absent, .absent, .all])
        XCTAssertNil(one.badge(one.rows[0]), "one conversation shows ticks, not counts")
        XCTAssertEqual(filing.picker(for: [13]).summary, "Not in a folder yet")
        let tagged = filing.picker(for: [12])
        XCTAssertEqual(tagged.rows.first { $0.folder.id == 1 }?.onlyByColor, .red, "in Work only by its tag")
        let batch = filing.picker(for: [10, 11, 12])
        XCTAssertEqual(batch.summary, "Each of the 3 is already in a folder")
        let kitchen = try XCTUnwrap(batch.rows.first { $0.folder.id == 2 })
        XCTAssertEqual(kitchen.state, .partial(2))
        XCTAssertEqual(batch.badge(kitchen), "2 of 3")
        let work = try XCTUnwrap(batch.rows.first { $0.folder.id == 1 })
        XCTAssertEqual(batch.badge(work), "1 of 3")
        XCTAssertEqual(filing.picker(for: [10, 13]).summary, "1 of 2 are already in a folder")
        XCTAssertEqual(filing.picker(for: [13, 14]).summary, "None of the 2 is in a folder")
        XCTAssertFalse(batch.showsSearch)
        let many = index(folders: (1...9).map { folder($0, "Folder \($0)") })
        XCTAssertTrue(many.picker(for: [1]).showsSearch, "search once there are more than eight")
        XCTAssertEqual(many.picker(for: [1]).filtered("der 9").map(\.folder.id), [9])
    }

    func testTagCoverageAndTapForASelection() {
        let filing = index(folders: [], tags: [(1, .red), (2, .red), (3, .blue), (1, .blue), (2, .blue)])
        XCTAssertEqual(filing.coverage(.red, [1, 2, 3]), .partial(2))
        XCTAssertTrue(filing.tapAdds(.red, [1, 2, 3]), "a dash gives it to all of them")
        XCTAssertEqual(filing.coverage(.blue, [1, 2, 3]), .all)
        XCTAssertFalse(filing.tapAdds(.blue, [1, 2, 3]), "a full one takes it off all of them")
        XCTAssertEqual(filing.coverage(.green, [1, 2]), .absent)
        XCTAssertEqual(filing.tagCounts([[1], [2], [3]]).map(\.tag), [.red, .blue])
        XCTAssertEqual(filing.tagCounts([[1], [2], [3]]).map(\.count), [2, 3])
    }

    func testTagNamesDefaultsEditingAndUniqueness() throws {
        var names = TagNames([.red: "  Work  ", .gray: "grey", .blue: ""])
        XCTAssertEqual(names.name(.red), "Work")
        XCTAssertEqual(names.name(.gray), "Grey", "the color's own name is no name")
        XCTAssertFalse(names.isNamed(.gray)); XCTAssertFalse(names.isNamed(.blue))
        XCTAssertEqual(try names.validated("  House\n  plans ", for: .green), "House plans")
        XCTAssertNil(try names.validated("   ", for: .red), "empty goes back to the color")
        XCTAssertThrowsError(try names.validated("work", for: .green)) { XCTAssertEqual($0 as? TagNames.EditError, .nameTaken) }
        XCTAssertThrowsError(try names.validated("Orange", for: .green), "another color's name is taken too")
        XCTAssertEqual(try names.validated("WORK", for: .red), "WORK", "a tag may change its own name's case")
        XCTAssertEqual(TagNames.clean(String(repeating: "a", count: 50), for: .red)?.count, TagNames.maximumLength)
        names = TagNames([.red: "Work", .orange: "Kids"])
        XCTAssertEqual(names.list([.red, .orange, .yellow]), "Work, Kids and Yellow")
    }

    // MARK: - Storage

    func testStoreDerivesFolderContentsLiveAndUndoesOnlyChangedLinks() throws {
        let f = try QueueFixture()
        var clock: Int64 = 10
        let store = CollectionsStore(database: f.database, now: { clock })
        let a = try f.conversation([("a", t0, t0 + 10_000)])
        let b = try f.conversation([("b", t0 + 3_600_000, t0 + 3_610_000)])
        let work = try store.create(name: "Work")
        try store.setColor(.red, collection: work)
        XCTAssertEqual(try store.members(collection: work), [])
        let added = try store.setTag(.red, true, conversations: [a, b])
        XCTAssertEqual(Set(added.keys), [a, b])
        XCTAssertEqual(try store.members(collection: work), [a, b], "a folder tagged red contains what is tagged red")
        XCTAssertEqual(try store.filed(collection: work), [], "nothing was copied into collection_item")
        XCTAssertEqual(try store.list().first?.conversations, 2)
        XCTAssertEqual(try store.collections(conversation: a).map(\.id), [work])
        try store.add(conversation: b, to: work)
        clock = 20
        _ = try store.setTag(.red, false, conversations: [a, b])
        XCTAssertEqual(try store.members(collection: work), [b], "untagged: gone unless filed by hand")
        _ = try store.setTag(.red, true, conversations: [a])
        XCTAssertEqual(try store.setColor(.blue, collection: work), .red)
        XCTAssertEqual(try store.members(collection: work), [b], "recolored: the red one leaves")
        try store.setColor(nil, collection: work)
        XCTAssertNil(try store.list().first?.color)
        // Undo of an add removes only what it added.
        try store.setColor(.red, collection: work)
        clock = 30
        let second = try store.setTag(.red, true, conversations: [a, b])
        XCTAssertEqual(Set(second.keys), [b], "a already had red")
        try store.undoTag(second, tag: .red, added: true)
        XCTAssertEqual(try store.tags(conversation: a), [.red]); XCTAssertEqual(try store.tags(conversation: b), [])
        let removed = try store.setTag(.red, false, conversations: [a])
        XCTAssertEqual(removed, [a: 20], "the original added_at is the undo payload")
        try store.undoTag(removed, tag: .red, added: false)
        XCTAssertEqual(try f.count("SELECT added_at FROM conversation_color WHERE conversation_id=?", [a]), 20)
        // Deleting the folder keeps tags; deleting the conversation takes its tags.
        try store.delete(work)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM collection_color"), 0)
        XCTAssertEqual(try store.tags(conversation: a), [.red])
        try f.write { try $0.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [a]) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_color"), 0)
        XCTAssertThrowsError(try f.write { try $0.execute(sql: "INSERT INTO conversation_color(conversation_id,color,added_at) VALUES(?,'teal',1)", arguments: [b]) },
                             "only the seven colors")
    }

    func testTagNamesPersistAndEveryEditAdvancesTheSnapshotSequence() throws {
        let f = try QueueFixture(onDisk: true), store = CollectionsStore(database: f.database)
        let c = try f.conversation([("a", t0, t0 + 10_000)])
        let folder = try store.create(name: "Work")
        for edit in [
            { try store.renameTag(.red, to: "Work") },
            { _ = try store.setTag(.red, true, conversations: [c]) },
            { _ = try store.setColor(.red, collection: folder) },
            { _ = try store.setColor(.blue, collection: folder) },
            { _ = try store.setTag(.red, false, conversations: [c]) },
            { _ = try store.setColor(nil, collection: folder) },
            { try store.renameTag(.red, to: "") }
        ] {
            let before = try f.count("SELECT value FROM change_seq")
            try edit()
            XCTAssertGreaterThan(try f.count("SELECT value FROM change_seq"), before)
        }
        XCTAssertTrue(RecapDatabase.accountSnapshotTables.isSuperset(of: RecapDatabase.colorTagTables))
        try store.renameTag(.green, to: "Kids")
        XCTAssertThrowsError(try store.renameTag(.blue, to: "kids"))
        _ = try store.setTag(.green, true, conversations: [c])
        try f.reopen()
        let snapshot = try f.database.queue.read(CollectionsStore.snapshot)
        XCTAssertEqual(snapshot.tagNames, [.green: "Kids"])
        XCTAssertEqual(snapshot.tags, [CollectionsStore.Tagging(conversationID: c, tag: .green)])
    }

    /// OBS1 catches the split bookmark count disagreeing with the override that sets it.
    func testBookmarkCountReadsOnItsOwn() throws {
        let f = try QueueFixture()
        let c = try f.conversation([("a", t0, t0 + 10_000)])
        XCTAssertEqual(try f.database.queue.read(CollectionsStore.bookmarkCount), 0)
        try ConversationBookmarks.set(true, conversation: c, database: f.database)
        XCTAssertEqual(try f.database.queue.read(CollectionsStore.bookmarkCount), 1)
    }

    /// The account snapshot is a copy of the whole database (`RecapDatabase.backup`); a restore opens it.
    func testSnapshotRoundTripKeepsTagsNamesAndFolderColours() throws {
        let f = try QueueFixture(onDisk: true), store = CollectionsStore(database: f.database)
        let c = try f.conversation([("a", t0, t0 + 10_000)])
        let folder = try store.create(name: "Work")
        try store.setColor(.purple, collection: folder)
        _ = try store.setTag(.purple, true, conversations: [c])
        try store.renameTag(.purple, to: "Clinic")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("org2-snapshot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("recap.sqlite")
        try f.database.backup(to: copy)
        let restored = try RecapDatabase(path: copy.path)
        let snapshot = try restored.queue.read(CollectionsStore.snapshot)
        XCTAssertEqual(snapshot.collections.first?.color, .purple)
        XCTAssertEqual(snapshot.tagNames, [.purple: "Clinic"])
        XCTAssertEqual(snapshot.filing.folderIDs(containing: c), [folder])
        XCTAssertEqual(try CollectionsStore(database: restored).members(collection: folder), [c])
        try restored.queue.close()
    }

    func testMigrationFreshAndUpgradeKeepFoldersAndInstallTriggers() throws {
        let fresh = try RecapDatabase(path: ":memory:")
        try fresh.queue.read { db in
            for table in RecapDatabase.colorTagTables {
                XCTAssertTrue(try db.tableExists(table), table)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)"), 0, "\(table) starts empty")
                let triggers = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name=?", arguments: [table]))
                XCTAssertEqual(triggers, Set(["i", "u", "d"].map { table + "_seq_" + $0 }), table)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("org2-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "ce1-close-timing")
        try old.queue.write { db in
            XCTAssertFalse(try db.tableExists("conversation_color"))
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(7,1,2,'2026-11-11','closed');
                INSERT INTO collection(id,uid,name,created_at) VALUES(3,'u3','Kitchen',5);
                INSERT INTO collection_item(collection_id,conversation_id,added_at) VALUES(3,7,6);
                """)
        }
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        let snapshot = try migrated.queue.read(CollectionsStore.snapshot)
        XCTAssertEqual(snapshot.collections.map(\.name), ["Kitchen"])
        XCTAssertNil(snapshot.collections.first?.color)
        XCTAssertEqual(snapshot.collections.first?.lastFiledAt, 6)
        XCTAssertEqual(snapshot.filing.folderIDs(containing: 7), [3], "hand filing survives the upgrade")
        XCTAssertEqual(snapshot.tags, [])
        try migrated.queue.close()
    }

    func testCombineKeepsTheUnionAndSeparateCopiesTagsToBothHalves() throws {
        let f = try QueueFixture(onDisk: true), store = CollectionsStore(database: f.database)
        let a = try f.conversation([("a", t0, t0 + 10_000), ("b", t0 + 70_000, t0 + 80_000)])
        let work = try store.create(name: "Work")
        try store.setColor(.red, collection: work)
        _ = try store.setTag(.red, true, conversations: [a])
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try op.separate(a, at: 2)
        var ids = try f.database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time") }
        XCTAssertEqual(ids.count, 2)
        for id in ids { XCTAssertEqual(try store.tags(conversation: id), [.red], "both halves keep the tag") }
        XCTAssertEqual(try store.members(collection: work), ids.sorted(), "so both are in the red folder")
        _ = try store.setTag(.blue, true, conversations: [ids[1]])
        try op.combineAny(ids[0], ids[1])
        ids = try f.database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time") }
        XCTAssertEqual(ids.count, 1)
        XCTAssertEqual(try store.tags(conversation: ids[0]), [.red, .blue], "Combine keeps the union")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_color c JOIN conversation v ON v.id=c.conversation_id WHERE v.state='merged'"), 0,
                       "a merged row keeps no tags of its own")
        let join = try XCTUnwrap(op.joins(start: t0, end: t0 + 80_000).last)
        try op.separateAgain(join)
        ids = try f.database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time") }
        XCTAssertEqual(ids.count, 2)
        for id in ids { XCTAssertTrue(try store.tags(conversation: id).contains(.red), "Separate Again copies the tags back") }
        try f.builder.rebuildAll()
        XCTAssertEqual(try store.members(collection: work), ids.sorted(), "a rebuild keeps tags and so color membership")
        try op.markNotConversation(ids[0])
        XCTAssertEqual(try store.tags(conversation: ids[0]), [.red, .blue], "Hidden stays tagged")
    }

    /// "Remove from Folder" on a member that is there by colour asks first, then takes the tag off; one Undo restores
    /// both the tag and a hand link it also had. A batch removal keeps colour members and says why.
    @MainActor func testRemoveFromFolderOnAColourMemberOffersToTakeTheTagOff() async throws {
        let f = try QueueFixture(), model = CollectionsModel(database: f.database, toasts: FixToasts())
        let a = try f.conversation([("a", t0, t0 + 10_000)])
        let b = try f.conversation([("b", t0 + 3_600_000, t0 + 3_610_000)])
        let work = try model.store.create(name: "Work")
        _ = try model.store.setColor(.red, collection: work)
        _ = try model.store.setTag(.red, true, conversations: [a, b])
        try model.store.add(conversation: b, to: work)
        model.reload()
        model.remove(a, from: work)
        let removal = try XCTUnwrap(model.colorRemoval)
        XCTAssertEqual(removal.tag, .red); XCTAssertEqual(removal.conversations, [a])
        XCTAssertTrue(model.contains(a, in: work), "nothing changes until confirmed")
        model.confirm(removal)
        XCTAssertNil(model.colorRemoval)
        XCTAssertFalse(model.contains(a, in: work)); XCTAssertEqual(try model.store.tags(conversation: a), [])
        let undo = try XCTUnwrap(model.toasts.current?.undo); await undo()
        XCTAssertTrue(model.contains(a, in: work))
        model.remove(b, from: work)
        let both = try XCTUnwrap(model.colorRemoval)
        XCTAssertEqual(both.conversations, [b])
        model.confirm(both)
        XCTAssertFalse(model.contains(b, in: work), "filed by hand and tagged: both go")
        let undoBoth = try XCTUnwrap(model.toasts.current?.undo); await undoBoth()
        XCTAssertEqual(try model.store.filed(collection: work), [b]); XCTAssertEqual(try model.store.tags(conversation: b), [.red])
        let folder = try XCTUnwrap(model.collection(work))
        XCTAssertTrue(model.remove([a, b], from: folder))
        XCTAssertEqual(try model.store.members(collection: work), [a, b], "a batch removal keeps what the color holds")
        XCTAssertEqual(model.toasts.current?.detail, "2 stay: tagged Red")
    }

    /// Batch filing does not turn derived colour membership into a permanent hand-filed link.
    @MainActor func testBatchFilingAddsOnlyConversationsMissingFromTheFolder() throws {
        let f = try QueueFixture(), model = CollectionsModel(database: f.database, toasts: FixToasts())
        let tagged = try f.conversation([("tagged", t0, t0 + 10_000)])
        let missing = try f.conversation([("missing", t0 + 3_600_000, t0 + 3_610_000)])
        let work = try model.store.create(name: "Work")
        _ = try model.store.setColor(.red, collection: work)
        _ = try model.store.setTag(.red, true, conversations: [tagged])
        model.reload()

        let folder = try XCTUnwrap(model.collection(work))
        XCTAssertTrue(model.add([tagged, missing], to: folder))
        XCTAssertEqual(try model.store.filed(collection: work), [missing])
        XCTAssertEqual(model.toasts.current?.title, "Filed 1 in Work")
    }

    /// Removing one folded card clears the folder colour and hand links from each stored row, and Undo restores both.
    @MainActor func testRemovingFoldedCardUsesEveryRow() async throws {
        let f = try QueueFixture(), model = CollectionsModel(database: f.database, toasts: FixToasts())
        let first = try f.conversation([("first", t0, t0 + 10_000)])
        let second = try f.conversation([("second", t0 + 20_000, t0 + 30_000)])
        let work = try model.store.create(name: "Work")
        _ = try model.store.setColor(.red, collection: work)
        _ = try model.store.setTag(.red, true, conversations: [first, second])
        try model.store.add(conversation: second, to: work)
        model.reload()

        model.remove([first, second], from: work)
        let removal = try XCTUnwrap(model.colorRemoval)
        XCTAssertEqual(removal.conversations, [first, second])
        model.confirm(removal)
        XCTAssertEqual(try model.store.tags(conversation: first), [])
        XCTAssertEqual(try model.store.tags(conversation: second), [])
        XCTAssertEqual(try model.store.filed(collection: work), [])

        let undo = try XCTUnwrap(model.toasts.current?.undo)
        await undo()
        XCTAssertEqual(try model.store.tags(conversation: first), [.red])
        XCTAssertEqual(try model.store.tags(conversation: second), [.red])
        XCTAssertEqual(try model.store.filed(collection: work), [second])
    }
}

/// Forget deletes a whole conversation's tags with it, as it does its folder links.
final class ColorTagsForgetTests: ForgetTestCase {
    func testForgettingAConversationRemovesItsTags() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha words", at(0), at(10))])
        let b = try f.conversation([("bravo words", at(300), at(310))])
        let store = CollectionsStore(database: f.database)
        let folder = try store.create(name: "Work")
        try store.setColor(.red, collection: folder)
        _ = try store.setTag(.red, true, conversations: [a, b])
        try store.add(conversation: a, to: folder)
        _ = try await f.forget(at(0), at(10))
        let left = try await f.database.queue.read { try Int64.fetchAll($0, sql: "SELECT conversation_id FROM conversation_color ORDER BY conversation_id") }
        XCTAssertEqual(left, [b])
        XCTAssertEqual(try store.members(collection: folder), [b])
        XCTAssertEqual(try store.filed(collection: folder), [])
    }
}
