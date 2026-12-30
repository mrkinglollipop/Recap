import XCTest
import GRDB
@testable import Recap

/// Flow 12 step 5: unfinished jobs and applied outputs that carried the range (R51 a, b; R56 a;
/// R57 a to d), and the P6 seam for a `received` job.
final class ForgetDependencyTests: ForgetTestCase {
    /// Five words, so a recap that repeats it quotes A (DEL2 matches runs of `ForgetQuotes.phrase` words).
    let marker = "ALPHAMARK quartz zebra plan seven"
    let openRouter = ConversationBuilder.JobSettings(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")

    /// A (extracted, its title and gist carry the marker) and B 300 s later, closed with its
    /// `new` job queued and not yet built. B's request will carry A on PREVIOUS.
    func aThenB(_ f: ForgetFixture) throws -> (a: Int64, b: Int64) {
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(title: "\(marker) title", gist: "\(marker) gist", items: [XItem(text: "alpha item")]))
        let b = try f.conversation([("bravo words", at(300), at(310))])
        return (a, b)
    }
    func noWordOfA(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.contains(marker), file: file, line: line)
        XCTAssertFalse(text.contains("alpha"), file: file, line: line)
    }
    func extractionOfB() -> String { extraction(title: "Bravo", gist: "bravo only", items: [XItem(text: "bravo item")]) }
    func job(_ f: ForgetFixture, _ id: Int64) throws -> Row { try XCTUnwrap(try f.rows("SELECT * FROM job WHERE id=?", [id]).first) }

    // MARK: - R51 a, b

    /// B's request built (queued again after an offline attempt). Catches B's body, inputs or
    /// upload file surviving, B not advancing, or B's next request still holding A.
    func testQueuedBuiltRequestCarryingAIsCancelledAndRebuiltWithoutA() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        let original = try XCTUnwrap(try f.desired(b).first)
        let prepared = try f.prepare(original)
        XCTAssertTrue(input(of: prepared.body).contains(marker), "B's request carries A on PREVIOUS")
        _ = try f.queue.writeUpload(prepared)
        _ = try f.queue.receive(prepared, .offline, pauses: f.pauses)
        XCTAssertEqual(try job(f, original.id)["state"] as String, "queued")
        XCTAssertNotNil(try job(f, original.id)["request_body"] as Data?)
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM job_input WHERE job_id=?", [original.id]), 0)
        let rev = try f.transcriptRev(b)

        try await f.forget(at(0), at(10))

        let row = try job(f, original.id)
        XCTAssertEqual(row["desired"] as Bool, false); XCTAssertEqual(row["state"] as String, "superseded")
        XCTAssertNil(row["request_body"] as Data?); XCTAssertNil(row["source_map"] as String?)
        XCTAssertEqual(row["purge_files"] as Int, 0, "the file is gone, so the mark is cleared")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job_input WHERE job_id=?", [original.id]), 0)
        XCTAssertFalse(f.uploadFiles().contains(original.key + ".json"))
        XCTAssertGreaterThan(try f.transcriptRev(b), rev)

        f.now += 120_000
        let http = FakeProcessingHTTP { _, _ in (xai(self.extractionOfB()), 200, [:]) }
        try await f.transport(http).run()
        XCTAssertEqual(http.uploads.count, 1)
        noWordOfA(input(of: http.uploads[0].body))
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(b))?.body.contains("Bravo"), true)
    }

    /// B `sending`, the request hanging until cancelled (R51 b, R31). Catches a forget that lets
    /// the live call run on, deletes the attempt's ledger, or keeps the upload file; B's next
    /// request holds no word of A.
    func testSendingRequestIsCancelledItsFileDeletedAndItsAttemptKept() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        let original = try XCTUnwrap(try f.desired(b).first)
        let calls = Box(0)
        let started = expectation(description: "B is in flight")
        let http = FakeProcessingHTTP { _, _ in
            calls.value += 1
            if calls.value == 1 {
                started.fulfill()
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
            return (xai(self.extractionOfB()), 200, [:])
        }
        let transport = f.transport(http, maxLive: 1)
        f.cancelTransfers = { await transport.cancelPurged() }
        let pass = Task { try await transport.run() }
        await fulfillment(of: [started], timeout: 10)
        XCTAssertTrue(f.uploadFiles().contains(original.key + ".json"))

        try await f.forget(at(0), at(10))
        try await pass.value

        let row = try job(f, original.id)
        XCTAssertEqual(row["state"] as String, "superseded"); XCTAssertEqual(row["desired"] as Bool, false)
        XCTAssertNil(row["request_body"] as Data?)
        XCTAssertEqual(row["purge_files"] as Int, 0)
        XCTAssertFalse(f.uploadFiles().contains(original.key + ".json"))
        let attempts = try f.rows("SELECT outcome,cost_source FROM job_attempt WHERE job_id=?", [original.id])
        XCTAssertEqual(attempts.map { $0["outcome"] as String? }, ["unknown"], "the attempt stays in the ledger")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job_input WHERE job_id=?", [original.id]), 0)
        XCTAssertEqual(http.uploads.count, 2, "the cancelled call, then B's new request")
        XCTAssertTrue(input(of: http.uploads[0].body).contains(marker), "bytes already sent cannot be recalled")
        noWordOfA(input(of: http.uploads[1].body))
    }

    /// B `batched` (the submission inserted directly). Catches a batched part left desired or
    /// with its body, or its uploaded submission not flagged for the batch worker (R76, P9).
    func testBatchedRequestIsCancelledAndItsSubmissionFlaggedForRemotePurge() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        let original = try XCTUnwrap(try f.desired(b).first)
        _ = try f.prepare(original)
        try f.write { db in
            try db.execute(sql: "INSERT INTO batch_submission(id,name,state,created_at,input_file_id) VALUES(1,'recap-one','open',0,'file-1')")
            try db.execute(sql: "INSERT INTO batch_submission(id,name,state,created_at) VALUES(2,'recap-two','creating',0)")
            try db.execute(sql: "UPDATE job SET state='batched',submission_id=1 WHERE id=?", arguments: [original.id])
        }
        let rev = try f.transcriptRev(b)
        try await f.forget(at(0), at(10))
        let row = try job(f, original.id)
        XCTAssertEqual(row["desired"] as Bool, false); XCTAssertNil(row["request_body"] as Data?)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job_input WHERE job_id=?", [original.id]), 0)
        XCTAssertEqual(try f.rows("SELECT purge_remote FROM batch_submission ORDER BY id").map { $0["purge_remote"] as Int }, [1, 0])
        XCTAssertGreaterThan(try f.transcriptRev(b), rev)
        let next = try XCTUnwrap(try f.desired(b).first { $0.state == "queued" })
        noWordOfA(input(of: try f.prepare(next).body))
    }

    // MARK: - R56 a, and a conversation that did not carry the range

    /// Catches an applied output that carried A surviving: in the forget transaction B's summary
    /// and untouched items go, a confirmed item stays, B's rev is higher and a
    /// `transcript_replaced` job is queued; after it applies (OpenRouter, with the batch route
    /// unavailable so it is sent live) nothing of B holds the marker. D, whose inputs never held A, is not queued.
    func testAppliedOutputThatCarriedAIsRedoneAndAnUnrelatedOneIsNot() async throws {
        let f = try ForgetFixture()
        let d = try f.conversation([("delta words", at(-1200), at(-1190))])
        try f.extract(d, extraction(title: "Delta", items: [XItem(text: "delta item")]))
        let (_, b) = try aThenB(f)
        let request = try f.extractCapturing(b, extraction(title: "Bravo \(marker)", gist: "echo \(marker)",
                                                           items: [XItem(text: "bravo plain \(marker)"), XItem(text: "bravo kept")]))
        XCTAssertTrue(request.contains(marker))
        let kept = try XCTUnwrap(try f.items(b).first { $0.text == "bravo kept" })
        try f.store.confirm(uid: kept.uid)
        let rev = try f.transcriptRev(b)
        let dJobs = try f.jobs(d).count
        f.settings = openRouter
        f.queue.batchRouteLive = { _ in true }

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.redone, [b])
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(b)))
        XCTAssertEqual(try f.items(b).map(\.uid), [kept.uid], "owner-touched items stay (R57 b)")
        XCTAssertGreaterThan(try f.transcriptRev(b), rev)
        let next = try XCTUnwrap(try f.desired(b).first)
        XCTAssertEqual(next.reason, "transcript_replaced"); XCTAssertEqual(next.route, "batch"); XCTAssertEqual(next.provider, "openrouter")
        XCTAssertTrue(try f.queue.due().contains { $0.id == next.id }, "An unavailable batch route sends OpenRouter work live")
        XCTAssertEqual(try f.jobs(d).count, dJobs, "D's inputs never overlapped the range")
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(d)))

        let redo = try f.extractCapturing(b, extraction(title: "Bravo again", items: [XItem(text: "bravo fresh")]))
        noWordOfA(redo)
        let summary = try XCTUnwrap(try f.store.summary(scope: "conversation", key: String(b)))
        XCTAssertFalse(summary.body.contains(marker))
        XCTAssertFalse(try f.items(b).contains { $0.text.contains(marker) })
    }

    // MARK: - R57 a (the chain)

    /// Catches a dependency followed one step only: A's marker reaches B's gist, and B's gist is
    /// C's PREVIOUS, and C's recap repeats it. Both B and C are redone, and after their jobs apply neither
    /// holds the marker. The same through a day rollup: its summary is deleted and its scope bumped.
    /// DEL2: D, next in the chain (C is its PREVIOUS), quotes none of it, so D keeps its recap and Versions.
    func testChainThroughDerivedTextIsFollowed() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        try f.extractCapturing(b, extraction(title: "Bravo", gist: "echo \(marker)", items: [XItem(text: "bravo item")]))
        let c = try f.conversation([("charlie words", at(600), at(610))])
        let cRequest = try f.extractCapturing(c, extraction(title: "Charlie", gist: "still on \(marker)", items: [XItem(text: "charlie item")]))
        XCTAssertTrue(cRequest.contains("echo \(marker)"), "B's gist is C's PREVIOUS")
        XCTAssertTrue(cRequest.contains("alpha") == false, "C never saw A directly")
        let d = try f.conversation([("delta words", at(900), at(910))])
        try f.extractCapturing(d, extraction(title: "Delta", gist: "delta only", items: [XItem(text: "delta item")]))
        try f.write { try RecapVersionStore.saveCurrent($0, conversationID: d, source: "Edit", now: 1) }
        let otherDay = "2026-11-12"
        let rollup = try f.insertRun(kind: "day", target: otherDay, spans: [(at(0), at(10))])
        try f.insertSummary(scope: "day", key: otherDay, body: "{\"gist\":\"\(marker)\"}", run: try XCTUnwrap(rollup.run))
        f.settings = openRouter

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(Set(outcome.redone), [b, c])
        XCTAssertEqual(outcome.keptRecaps, [d], "D had the chain as background and quotes none of it")
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(d))?.body.contains("Delta"), true)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [d]), 1)
        XCTAssertEqual(try f.items(d).count, 1)
        for conversation in [b, c] {
            XCTAssertNil(try f.store.summary(scope: "conversation", key: String(conversation)))
            XCTAssertEqual(try f.items(conversation).count, 0)
            XCTAssertEqual(try f.desired(conversation).count, 1)
        }
        XCTAssertNil(try f.store.summary(scope: "day", key: otherDay))
        XCTAssertGreaterThan(try f.value("SELECT rev FROM rollup_input WHERE scope_key=?", [otherDay]) ?? 0 as Int64, 0)

        noWordOfA(try f.extractCapturing(b, extraction(title: "Bravo", gist: "bravo only", items: [])))
        noWordOfA(try f.extractCapturing(c, extraction(title: "Charlie", gist: "charlie only", items: [])))
        for conversation in [b, c] {
            XCTAssertFalse(try XCTUnwrap(try f.store.summary(scope: "conversation", key: String(conversation))).body.contains(marker))
        }
    }

    /// Bugbot on #980: a day summary judged before a recap this delete redoes, that repeats only that recap's
    /// words. C quotes the marker and is redone after the summary was checked. Catches the sweep stopping
    /// with the summary kept because no new person or topic came up.
    func testASummaryRepeatingARecapThisDeleteRedidGoesToo() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        try f.extractCapturing(b, extraction(title: "Bravo", gist: "echo \(marker)", items: [XItem(text: "bravo item")]))
        let c = try f.conversation([("charlie words", at(600), at(610))])
        try f.extractCapturing(c, extraction(title: "Charlie", gist: "still on \(marker); the blue heron nests by the mill pond",
                                             items: [XItem(text: "charlie item")]))
        let otherDay = "2026-11-14"
        let rollup = try f.insertRun(kind: "day", target: otherDay, spans: [(at(0), at(10))])
        try f.insertSummary(scope: "day", key: otherDay, body: "{\"gist\":\"Saw the blue heron nests by the mill pond\"}", run: try XCTUnwrap(rollup.run))
        f.settings = openRouter

        let outcome = try f.commit(at(0), at(10))
        XCTAssertTrue(outcome.redone.contains(c))
        XCTAssertNil(try f.store.summary(scope: "day", key: otherDay), "it repeats C's recap, which held the deleted words")
    }

    // MARK: - R57 b, R57 d (named people)

    /// Dana is supported only by A. B's done extraction had Dana on its PEOPLE list and wrote her name
    /// in its recap; Q's had her on the list only (DEL2); E has an unfinished two-part generation whose
    /// part 2 names Dana; a day rollup job names Dana.
    /// Catches a person dependency missed, a generation cancelled in part, an owner-touched item
    /// lost, a dependency read after the cascade removed it (R57 d), or a recap thrown out because a
    /// name it never used was on its background list (the delete-sweep route DEL2 closes).
    func testJobsNamingADeletedPersonAreRedoneOrCancelledWhole() async throws {
        let f = try ForgetFixture()
        let b = try f.conversation([("bravo words", at(-1200), at(-1190))])
        try f.extract(b, extraction(title: "Bravo", gist: "Called dana about the fence", items: [XItem(text: "bravo plain"), XItem(text: "bravo kept")]))
        let kept = try XCTUnwrap(try f.items(b).first { $0.text == "bravo kept" })
        try f.store.confirm(uid: kept.uid)
        let q = try f.conversation([("quebec words", at(-2400), at(-2390))])
        try f.extract(q, extraction(title: "Quebec", gist: "Groceries", items: [XItem(text: "buy danish pastry")]))
        try f.write { try RecapVersionStore.saveCurrent($0, conversationID: q, source: "Edit", now: 1) }
        let qDone = try XCTUnwrap(try f.jobs(q).first { $0.state == "done" })
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(people: [("np1", "Dana")], items: [XItem(text: "alpha item", person: "np1")]))
        let dana: Int64 = try XCTUnwrap(f.value("SELECT id FROM person WHERE name='Dana'"))
        let bDone = try XCTUnwrap(try f.jobs(b).first { $0.state == "done" })
        let e = try f.conversation([("echo words", at(1800), at(1810))])
        let part1 = try XCTUnwrap(try f.desired(e).first)
        let rollup = try f.insertRun(kind: "day", target: "2026-11-11", jobState: "queued", people: [dana]).job
        try f.write { db in
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) VALUES(?,?)", arguments: [bDone.id, dana])
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) VALUES(?,?)", arguments: [qDone.id, dana])
            try db.execute(sql: "UPDATE job SET parts=2 WHERE id=?", arguments: [part1.id])
            try db.execute(sql: """
                INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,request_body,created_at,updated_at)
                VALUES('e-part-2',?,'extract',?,2,2,?,'new','live','queued','xai','grok-4.7','low',?,?,X'00',0,0)
                """, arguments: [part1.generation, String(e), part1.inputRev, part1.promptVersion, part1.schemaVersion])
            try db.execute(sql: "INSERT INTO job_input(job_id,person_id) VALUES(?,?)", arguments: [db.lastInsertedRowID, dana])
        }
        let bRev = try f.transcriptRev(b)

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.deletedPeople, [dana])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job_input WHERE person_id=?", [dana]), 0)
        // B: redone although its inputs never overlapped A's span.
        XCTAssertTrue(outcome.redone.contains(b))
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(b)))
        XCTAssertEqual(try f.items(b).map(\.uid), [kept.uid])
        XCTAssertGreaterThan(try f.transcriptRev(b), bRev)
        XCTAssertEqual(try f.desired(b).count, 1)
        // Q: Dana was only on its list ("danish" is not her name), so its recap, Versions and key detail stay.
        XCTAssertFalse(outcome.redone.contains(q))
        XCTAssertEqual(outcome.keptRecaps, [q])
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(q)))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [q]), 1)
        XCTAssertEqual(try f.items(q).count, 1)
        XCTAssertEqual(try f.desired(q).count, 0, "nothing is queued for Q")
        // E: both parts stop together (invariant 5), and E is queued again.
        let eGeneration = try f.rows("SELECT state,desired FROM job WHERE generation=?", [part1.generation])
        XCTAssertEqual(eGeneration.map { $0["state"] as String }, ["superseded", "superseded"])
        XCTAssertEqual(eGeneration.map { $0["desired"] as Bool }, [false, false])
        XCTAssertEqual(try f.desired(e).count, 1)
        // The rollup job is cancelled the same way, with no new rollup job.
        XCTAssertEqual(try job(f, rollup)["state"] as String, "superseded")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM job WHERE kind='day'"), 1)
    }

    // MARK: - DEL2: a delete never sweeps unrelated recaps

    /// Trigger 2. Deleting one line of a long conversation used to drop every person link of the card first,
    /// so everyone it mentioned was deleted and every recap with them on its PEOPLE list thrown out. Catches
    /// Dana (still named in the kept words, her only item gone with the deleted line) deleted, or R (her name
    /// on its list only) redone; Ezra, named only in the deleted line, still goes.
    func testDeletingALineKeepsPeopleStillNamedInTheRestOfTheCard() async throws {
        let f = try ForgetFixture()
        let p = try f.conversation([("Dana fixed the gate", at(0), at(5)), ("Ezra owes forty dollars", at(5), at(10))])
        try f.extract(p, extraction(title: "Gate", people: [("np1", "Dana"), ("np2", "Ezra")],
                                    items: [XItem(text: "gate fixed", chunks: ["c2"], person: "np1"), XItem(text: "forty dollars", chunks: ["c2"], person: "np2")]))
        let r = try f.conversation([("romeo words", at(1200), at(1210))])
        try f.extract(r, extraction(title: "Romeo", gist: "romeo only", items: [XItem(text: "romeo item")]))
        let dana: Int64 = try XCTUnwrap(f.value("SELECT id FROM person WHERE name='Dana'"))
        let ezra: Int64 = try XCTUnwrap(f.value("SELECT id FROM person WHERE name='Ezra'"))
        XCTAssertGreaterThan(try f.count("SELECT COUNT(*) FROM job_input ji JOIN job j ON j.id=ji.job_id WHERE j.target=? AND ji.person_id=?", [String(r), dana]), 0)

        let outcome = try f.commit(at(5), at(10))
        XCTAssertEqual(outcome.partlyCovered, [p])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [p, dana]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE id=?", [dana]), 1)
        XCTAssertEqual(outcome.deletedPeople, [ezra])
        XCTAssertFalse(outcome.redone.contains(r))
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(r)))
    }

    /// Bugbot on #980: the kept line says only "Dana", the person is "Dana Miller". Catches the link dropped (and
    /// Dana Miller deleted, and every recap naming her sent through step 5) because the full name is not in the kept words.
    func testAKeptLineWithTheFirstNameKeepsThePerson() async throws {
        let f = try ForgetFixture()
        let p = try f.conversation([("Dana fixed the gate", at(0), at(5)), ("Ezra owes forty dollars", at(5), at(10))])
        try f.extract(p, extraction(title: "Gate", people: [("np1", "Dana Miller"), ("np2", "Ezra")],
                                    items: [XItem(text: "gate fixed", chunks: ["c2"], person: "np1"), XItem(text: "forty dollars", chunks: ["c2"], person: "np2")]))
        let dana: Int64 = try XCTUnwrap(f.value("SELECT id FROM person WHERE name='Dana Miller'"))

        let outcome = try f.commit(at(5), at(10))
        XCTAssertEqual(outcome.partlyCovered, [p])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [p, dana]), 1)
        XCTAssertFalse(outcome.deletedPeople.contains(dana))
    }

    /// Bugbot on #980: the words of a cut line that `keepOtherSide` puts back were kept, not deleted. Catches
    /// them left in the forgotten text, where a recap repeating the kept side would be thrown out for it.
    func testWordsPutBackOnTheOtherSideOfACutAreNotForgotten() throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        try f.write { db in
            let segment = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT segment_id FROM transcript_chunk LIMIT 1"))
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                           arguments: [segment, Double(at(20)) / 1000, Double(at(40)) / 1000, "Because they buy the credits. You don't lose them."])
            let id = db.lastInsertedRowID
            let start = at(30) - ForgetSteps.widening, end = at(40) + ForgetSteps.widening
            let lines = try ForgetSteps.lines(db, segmentID: segment, start: start, end: end)
            // The delete takes the line; the other side of the cut comes back in the same row.
            try db.execute(sql: "UPDATE transcript_chunk SET text='Because they buy the credits.',end_time=? WHERE id=?", arguments: [Double(at(30)) / 1000, id])
            let hull = ForgottenHull(id: 1, segmentID: segment, segmentUID: "u", start: at(30), end: at(40), chosenStart: at(30), chosenEnd: at(40))
            let text = try ForgetSteps.forgottenText(db, segmentID: segment, before: lines, hull: hull, start: start, end: end)
            XCTAssertEqual(text.map { $0.trimmingCharacters(in: .whitespaces) }, ["You don't lose them."])
        }
    }

    /// Bugbot on #980 (second pass): a kept part is cut out once, from its own line. "Sure thing." said on a
    /// deleted line and kept on the cut line stays forgotten where it was deleted.
    func testAKeptPartIsCutOnlyFromItsOwnLine() throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        try f.write { db in
            let segment = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT segment_id FROM transcript_chunk LIMIT 1"))
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                           arguments: [segment, Double(at(20)) / 1000, Double(at(25)) / 1000, "Sure thing."])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                           arguments: [segment, Double(at(25)) / 1000, Double(at(40)) / 1000, "Sure thing. Lunch is at noon."])
            let cutLine = db.lastInsertedRowID
            let start = at(20) - ForgetSteps.widening, end = at(40) + ForgetSteps.widening
            let lines = try ForgetSteps.lines(db, segmentID: segment, start: start, end: end)
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time=?", arguments: [Double(at(20)) / 1000])
            try db.execute(sql: "UPDATE transcript_chunk SET text='Sure thing.',end_time=? WHERE id=?", arguments: [Double(at(27)) / 1000, cutLine])
            let hull = ForgottenHull(id: 1, segmentID: segment, segmentUID: "u", start: at(20), end: at(40), chosenStart: at(20), chosenEnd: at(40))
            let text = try ForgetSteps.forgottenText(db, segmentID: segment, before: lines, hull: hull, start: start, end: end)
            XCTAssertEqual(text.map { $0.trimmingCharacters(in: .whitespaces) }, ["Sure thing.", "Lunch is at noon."])
        }
    }

    /// Trigger 3. A topic an earlier rewrite left with no support, still on Q's TOPICS list and even in Q's
    /// recap, is not this delete's: catches it swept by a delete of an unrelated card, and Q thrown out with it.
    func testATopicLeftUnsupportedEarlierIsNotSweptByAnUnrelatedDelete() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words", at(0), at(10))])
        let q = try f.conversation([("quebec words", at(1200), at(1210))])
        try f.extract(q, extraction(title: "Quebec", gist: "More on the boat repair", items: [XItem(text: "quebec item")]))
        var topic: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO thread(title) VALUES('Boat repair')"); topic = db.lastInsertedRowID
            let job = try Int64.fetchOne(db, sql: "SELECT id FROM job WHERE target=? AND state='done'", arguments: [String(q)])!
            try db.execute(sql: "INSERT INTO job_input(job_id,thread_id) VALUES(?,?)", arguments: [job, topic])
        }

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.deletedThreads, [])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM thread WHERE id=?", [topic]), 1)
        XCTAssertEqual(outcome.redone, [])
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(q)))
    }

    /// agy audit of #980. "Zoe Park" is named only in A. Q's recap never names her, but an earlier Version did;
    /// R's recap calls her "Zoe"; S names her only in its section write-up (the layout). Catches a Version,
    /// a first name or a layout keeping deleted words in a recap that stays.
    func testWordsOfTheDeleteLeaveVersionsLayoutsAndFirstNamesToo() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(people: [("np1", "Zoe Park")], items: [XItem(text: "alpha item", person: "np1")]))
        let q = try f.conversation([("quebec words", at(1200), at(1210))])
        try f.extract(q, extraction(title: "Quebec", gist: "Groceries", items: [XItem(text: "quebec item")]))
        let r = try f.conversation([("romeo words", at(2400), at(2410))])
        try f.extract(r, extraction(title: "Romeo", gist: "Zoe came by", items: [XItem(text: "romeo item")]))
        let s = try f.conversation([("sierra words", at(3600), at(3610))])
        try f.extract(s, extraction(title: "Sierra", gist: "sierra only", items: [XItem(text: "sierra item")]))
        var oldVersion: Int64 = 0, keptVersion: Int64 = 0
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?",
                           arguments: ["{\"sections\":[{\"heading\":\"Notes\",\"body\":\"Asked Zoe Park about it\"}]}", String(s)])
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(?,1,'Edit','{\"title\":\"Zoe Park visit\"}')", arguments: [q])
            oldVersion = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(?,2,'Edit','{\"title\":\"Groceries\"}')", arguments: [q])
            keptVersion = db.lastInsertedRowID
        }

        let outcome = try f.commit(at(0), at(10))
        XCTAssertTrue(outcome.keptRecaps.contains(q))
        XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(q)))
        XCTAssertEqual(try f.rows("SELECT id FROM recap_version WHERE conversation_id=?", [q]).map { $0["id"] as Int64 }, [keptVersion],
                       "the Version that named her goes, the other stays (\(oldVersion))")
        XCTAssertTrue(outcome.redone.contains(r), "\"Zoe\" alone is her name")
        XCTAssertTrue(outcome.redone.contains(s), "the write-up is part of the recap")
    }

    /// Confirm audit of #980: a removed topic's first word is no name. "Home loan" is A's only topic; V's recap
    /// says "home" but never the topic. Catches V redone (or its Version deleted) for the word "home".
    func testARemovedTopicsFirstWordIsNotAName() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(threads: [("nt1", "Home loan")], items: [XItem(text: "alpha item", thread: "nt1")]))
        let v = try f.conversation([("victor words", at(1200), at(1210))])
        try f.extract(v, extraction(title: "Victor", gist: "Drove home early", items: [XItem(text: "victor item")]))
        try f.write { try RecapVersionStore.saveCurrent($0, conversationID: v, source: "Edit", now: 1) }

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.deletedThreads.count, 1)
        XCTAssertFalse(outcome.redone.contains(v))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [v]), 1)
        XCTAssertEqual(ForgetQuotes.firstName("Dr Patel"), "patel", "past an honorific, the name itself")
        XCTAssertEqual(ForgetQuotes.firstName("Dr"), nil)
        XCTAssertEqual(ForgetQuotes.firstName("Patel"), nil, "one word is the whole name already")
        XCTAssertEqual(ForgetQuotes.firstName("Dana Miller"), "dana")
    }

    /// The hard stop. Zoe is named only in A, and seven later recaps wrote her name without linking her.
    /// Catches one delete throwing out more than `outsideRedoLimit` recaps it did not touch: five are
    /// redone, the other two keep their current recap (only their Versions that name her go) and are reported.
    func testOneDeleteRedoesAtMostAHandfulOfRecapsOutsideIt() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(people: [("np1", "Zoe")], items: [XItem(text: "alpha item", person: "np1")]))
        var others: [Int64] = []
        for index in 1...7 {
            let id = try f.conversation([("other words \(index)", at(Int64(index) * 1200), at(Int64(index) * 1200 + 10))])
            try f.extract(id, extraction(title: "Other \(index)", gist: "Zoe stopped by", items: [XItem(text: "item \(index)")]))
            try f.write { try RecapVersionStore.saveCurrent($0, conversationID: id, source: "Edit", now: 1) }
            others.append(id)
        }
        XCTAssertEqual(ForgetSteps.outsideRedoLimit, 5)

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.deletedConversations, [a])
        XCTAssertEqual(outcome.redone, Array(others.prefix(5)))
        XCTAssertEqual(outcome.heldByLimit, Array(others.suffix(2)))
        for id in others.suffix(2) {
            XCTAssertNotNil(try f.store.summary(scope: "conversation", key: String(id)))
            XCTAssertEqual(try f.count("SELECT COUNT(*) FROM recap_version WHERE conversation_id=?", [id]), 0,
                           "its current recap stays, but a Version that names her still goes")
            XCTAssertEqual(try f.desired(id).count, 0)
        }
    }

    /// Release review #984 M1: replaying a delete after a restore has no stop. The snapshot predates the delete,
    /// so all seven recaps that name Zoe must lose her name. Catches the live delete's limit of 5 applied to replay,
    /// leaving two recaps (and so the mirror and the next backup) with the deleted name.
    func testReplayAfterARestoreRedoesEveryRecapThatQuotesTheDelete() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("alpha words", at(0), at(10))])
        try f.extract(a, extraction(people: [("np1", "Zoe")], items: [XItem(text: "alpha item", person: "np1")]))
        var others: [Int64] = []
        for index in 1...7 {
            let id = try f.conversation([("other words \(index)", at(Int64(index) * 1200), at(Int64(index) * 1200 + 10))])
            try f.extract(id, extraction(title: "Other \(index)", gist: "Zoe stopped by", items: [XItem(text: "item \(index)")]))
            others.append(id)
        }
        try f.journal(kind: "forget", itemUID: nil, payload: ["ranges": [["segment_uid": ForgetFixture.segmentUID(1), "start_time": at(0), "end_time": at(10),
                                                                         "chosen_start": at(0), "chosen_end": at(10)] as [String: Any]]], replayed: false)
        let journal = OwnerJournal(database: f.database, repository: f.repository, builder: f.builder, store: f.store,
                                   settings: { [unowned f] in f.settings }, now: { [unowned f] in f.now })
        try journal.replay()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE name='Zoe'"), 0)
        for id in others {
            XCTAssertNil(try f.store.summary(scope: "conversation", key: String(id)), "recap \(id) named Zoe")
            XCTAssertEqual(try f.desired(id).count, 1)
        }
    }

    // MARK: - R57 c (judged by the run)

    /// Fix round 3. Catches a sweep that stops after two rounds. Each deletion exposes the next
    /// orphan, so the chain is four rounds long:
    /// 1. the hull overlaps run D0, whose item in C1 is the only support of person Xena;
    /// 2. a job naming Xena (D1) made C2's item, the only support of person Yara;
    /// 3. a job naming Yara (D2) made C3's item, the only support of topic Zeppelin;
    /// 4. a job naming Zeppelin (D3) made C4's item, which supports nothing.
    /// Every entity goes, every conversation is redone once, and no request names any of them.
    func testASweepChainOfFourRounds() async throws {
        let f = try ForgetFixture()
        try f.conversation([("alpha words about the lake house", at(0), at(10))])
        let c1 = try f.conversation([("one words", at(1200), at(1210))])
        let c2 = try f.conversation([("two words", at(2400), at(2410))])
        let c3 = try f.conversation([("three words", at(3600), at(3610))])
        let c4 = try f.conversation([("four words", at(4800), at(4810))])
        var xena: Int64 = 0, yara: Int64 = 0, zeppelin: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(name) VALUES('Xena')"); xena = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO person(name) VALUES('Yara')"); yara = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO thread(title) VALUES('Zeppelin')"); zeppelin = db.lastInsertedRowID
        }
        let d0 = try f.insertRun(target: String(c1), spans: [(at(5), at(8))]).run!
        let d1 = try f.insertRun(target: String(c2), people: [xena]).run!
        let d2 = try f.insertRun(target: String(c3), people: [yara]).run!
        let d3 = try f.insertRun(target: String(c4), threads: [zeppelin]).run!
        // DEL2: each output quotes what the round before removed (the deleted words, then each name).
        let items: [(String, Int64, Int64, Int64, Int64?, Int64?, String)] = [
            ("i1", c1, d0, at(1200), xena, nil, "alpha words about the lake house"), ("i2", c2, d1, at(2400), yara, nil, "met Xena"),
            ("i3", c3, d2, at(3600), nil, zeppelin, "Yara called"), ("i4", c4, d3, at(4800), nil, nil, "the Zeppelin ride")]
        try f.write { db in
            for (uid, conversation, run, start, person, thread, text) in items {
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,person_id,thread_id) VALUES(?,?,?,'fact',?,'high',?,?)",
                               arguments: [uid, conversation, run, text, person, thread])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')", arguments: [db.lastInsertedRowID, start, start + 1000])
            }
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE name IN ('Xena','Yara')"), 2)

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(outcome.sweepRounds, 4, "one round per link of the chain")
        XCTAssertEqual(Set(outcome.deletedPeople), [xena, yara]); XCTAssertEqual(outcome.deletedThreads, [zeppelin])
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE name IN ('Xena','Yara')"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM thread WHERE title='Zeppelin'"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE uid IN ('i1','i2','i3','i4')"), 0)
        XCTAssertEqual(outcome.redone.sorted(), [c1, c2, c3, c4].sorted(), "each conversation is redone exactly once")
        for conversation in [c1, c2, c3, c4] {
            let request = try f.extractCapturing(conversation, extraction(title: "Redone", items: []))
            for name in ["Xena", "Yara", "Zeppelin"] { XCTAssertFalse(request.contains(name), "\(name) in the request for \(conversation)") }
        }
    }

    /// Catches outputs judged by `conversation.run_id` alone. S is a split conversation: part 1's
    /// run is the row's run; part 2 carried A. Forgetting A redoes S. An untouched item moved by
    /// recomputation into E, made by a run that carried A, is found through `item.run_id`.
    /// Fix round 2: that moved item was the last support of person Moira and topic "Moving day"
    /// (their first links were replaced). Step 5 deletes it, so the sweep must run again: both
    /// are deleted, a done job of G that named Moira is collected before the cascade and G is
    /// redone, their names are blanked in the journal, and E's redo request names neither.
    func testOutputsAreJudgedByTheirOwnRun() async throws {
        let f = try ForgetFixture()
        let quote = "alpha words said at the lake"  // DEL2: S's and E's outputs quote the deleted words
        try f.conversation([(quote, at(0), at(10))])
        let s = try f.conversation([("sierra words", at(1200), at(1210))])
        let e = try f.conversation([("echo words", at(2400), at(2410))])
        var run1: Int64 = 0, run2: Int64 = 0
        try f.write { db in
            for part in [1, 2] {
                try db.execute(sql: """
                    INSERT INTO job(job_key,generation,kind,target,part,parts,input_rev,reason,route,state,provider,model,effort,prompt_version,schema_version,created_at,updated_at)
                    VALUES(?,'gen-split','extract',?,?,2,0,'new','live','done','xai','grok-4.7','low',1,1,0,0)
                    """, arguments: ["split-\(part)", String(s), part])
                let job = db.lastInsertedRowID
                try db.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(?,?,?)",
                               arguments: [job, part == 1 ? at(1200) : at(0), part == 1 ? at(1210) : at(10)])
                try db.execute(sql: "INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(?,'extract',?,0,'xai','grok-4.7',1,1,'cloud',0)", arguments: [job, String(s)])
                if part == 1 { run1 = db.lastInsertedRowID } else { run2 = db.lastInsertedRowID }
            }
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run1, s])
        }
        try f.insertSummary(scope: "conversation", key: String(s), body: "{\"title\":\"split\"}", run: run1)
        let moved = try f.insertRun(target: "424242", spans: [(at(5), at(8))]).run!
        var moira: Int64 = 0, topic: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(name) VALUES('Moira')"); moira = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO thread(title) VALUES('Moving day')"); topic = db.lastInsertedRowID
            for (uid, conversation, run, start) in [("s-item", s, run2, at(1200)), ("moved", e, moved, at(2400))] {
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,person_id,thread_id) VALUES(?,?,?,'fact',?,'high',?,?)",
                               arguments: [uid, conversation, run, quote, uid == "moved" ? moira : nil, uid == "moved" ? topic : nil])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'q')", arguments: [db.lastInsertedRowID, start, start + 1000])
            }
        }
        let g = try f.conversation([("golf words", at(3600), at(3610))])
        let gRun = try f.insertRun(target: String(g), people: [moira]).run!
        try f.insertSummary(scope: "conversation", key: String(g), body: "{\"title\":\"Moira golf\"}", run: gRun)
        try f.journal(kind: "edit", itemUID: "elsewhere", payload: ["uid": "elsewhere", "text": "kept", "person_name": "moira", "thread_title": "MOVING DAY",
                                                                    "sources": [["segment_uid": ForgetFixture.segmentUID(1), "start_time": at(3600), "end_time": at(3605), "quote": "kept"]]])
        let (sRev, eRev) = (try f.transcriptRev(s), try f.transcriptRev(e))

        let outcome = try f.commit(at(0), at(10))
        XCTAssertEqual(Set(outcome.redone), [s, e, g])
        XCTAssertEqual(outcome.sweepRounds, 2)
        XCTAssertTrue(outcome.deletedPeople.contains(moira)); XCTAssertTrue(outcome.deletedThreads.contains(topic))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE id=?", [moira]), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM thread WHERE id=?", [topic]), 0)
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(g)), "G's output named Moira")
        let elsewhere = try XCTUnwrap(try f.payloads().first { $0["uid"] as? String == "elsewhere" })
        XCTAssertEqual(elsewhere["person_name"] as? String, ""); XCTAssertEqual(elsewhere["thread_title"] as? String, "")
        XCTAssertEqual(elsewhere["text"] as? String, "kept")
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(s)))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM item WHERE uid IN ('s-item','moved')"), 0)
        XCTAssertGreaterThan(try f.transcriptRev(s), sRev); XCTAssertGreaterThan(try f.transcriptRev(e), eRev)
        XCTAssertEqual(try f.desired(s).first?.reason, "transcript_replaced")
        XCTAssertEqual(try f.desired(e).first?.reason, "transcript_replaced")
        for conversation in [e, g] {
            let request = try f.extractCapturing(conversation, extraction(title: "Redone", items: []))
            XCTAssertFalse(request.contains("Moira")); XCTAssertFalse(request.contains("Moving day"))
        }
    }

    // MARK: - P6 seam: a received job

    /// Catches a forgotten `received` job applied later, its model output kept, or a second ledger
    /// row: it is recorded with `applied = 0` (cost kept on its attempt) and superseded with its
    /// response body gone, in the forget transaction; a later apply writes nothing more.
    func testReceivedJobIsDrainedWithItsCostKept() async throws {
        let f = try ForgetFixture()
        let (_, b) = try aThenB(f)
        let original = try XCTUnwrap(try f.desired(b).first)
        let prepared = try f.prepare(original)
        XCTAssertEqual(try f.respond(prepared, extractionOfB()), .received)
        XCTAssertNotNil(try job(f, original.id)["response_body"] as Data?)

        try await f.forget(at(0), at(10))
        let row = try job(f, original.id)
        XCTAssertEqual(row["state"] as String, "superseded"); XCTAssertNil(row["response_body"] as Data?)
        let runs = try f.rows("SELECT applied FROM run WHERE job_id=?", [original.id])
        XCTAssertEqual(runs.map { $0["applied"] as Bool }, [false])
        XCTAssertEqual(try f.value("SELECT cost_microusd FROM job_attempt WHERE job_id=?", [original.id]) as Int64?, 100_000)
        try f.queue.applyReady()
        try f.queue.recover()
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM run WHERE job_id=?", [original.id]), 1)
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(b)))
    }
}
