import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class VRARenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact), ("unfolded", .init(width: 951, height: 669), .regular)]
    private let now = Date(timeIntervalSince1970: 1_794_588_000)
    private func fixture(count: Int = 5) throws -> (PeopleTopicsModel, AskCoordinator, Int64, PersonVoiceModel) {
        let db = try RecapDatabase(path: ":memory:")
        let person = try PeopleTopicsStore(database: db).addPerson(name: "Nora")
        let words = ["I booked the vet for Friday at four.", "Did you ever call your sister back?", "The blue tile looked better in daylight.", "I’ll pick up the kids at three.", "Let’s skip the party this year."]
        try db.queue.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract','fixture',1,'apple_fm','fixture',1,1,'device',1)")
            let run = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [person])
            let profile = db.lastInsertedRowID
            var seed = [Float](repeating: 0, count: 256); seed[0] = 1
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)", arguments: [profile, VoiceMath.encode(seed)])
            for index in 0..<count {
                let at = Int64(now.timeIntervalSince1970 * 1000) - Int64(index) * 86_400_000
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(?,?)", arguments: [at, "fixture-\(index).opuslog"])
                let segment = db.lastInsertedRowID
                var vector = seed; vector[0] = 0.55; vector[index + 1] = sqrt(1 - 0.55 * 0.55)
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,voice_cluster) VALUES(?,?,?,?,?,?,?)", arguments: [segment, at, at + 8_000, at, "S1", VoiceMath.encode(vector), index + 48])
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [segment, Double(at) / 1000, Double(at + 8_000) / 1000, words[index % words.count]])
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-13','closed')", arguments: [at, at + 8_000])
                let conversation = db.lastInsertedRowID
                let titles = ["Saturday errands", "Dinner", "Kitchen plans", "Morning", "Drive home"]
                let body = String(data: try JSONSerialization.data(withJSONObject: ["title": titles[index % titles.count]]), encoding: .utf8)!
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,?)", arguments: [String(conversation), body, run])
                try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [conversation, person])
            }
        }
        let people = PeopleTopicsModel(database: db); people.reload()
        let ask = AskCoordinator(database: db, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: db)))
        let voice = PersonVoiceModel(personID: person, store: SpeakerStore(database: db), name: "Nora")
        return (people, ask, person, voice)
    }
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("VRA-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
    private func revealReview(_ view: UIView, _ match: (String) -> Bool = { $0 == "That’s Nora" }) async throws {
        // Real Lists retain lazy rows below the initial viewport at AX5; scroll to the section.
        for _ in 0..<12 {
            if LiveAccessibility.elements(in: view).contains(where: { match($0.label) && $0.object.accessibilityFrame.intersects(view.bounds) }) { return }
            let scroll = try XCTUnwrap(scrollViews(view).max(by: { $0.bounds.width < $1.bounds.width }))
            scroll.setContentOffset(.init(x: 0, y: min(scroll.contentOffset.y + 180, max(0, scroll.contentSize.height - scroll.bounds.height))), animated: false)
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    func testPersonAndVoicePagesFoldedUnfoldedDefaultAX5LightDark() async throws {
        for (pose, size, sizeClass) in poses {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (color, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let (people, ask, person, voice) = try fixture(); await voice.reload()
                    XCTAssertEqual(voice.checks.count, 5, "VOICE2: Are these Nora? is back")
                    let personPage: AnyView = sizeClass == .regular
                        ? AnyView(PeopleView(model: people, ask: ask, initialSelection: person))
                        : AnyView(NavigationStack { PersonPage(model: people, ask: ask, personID: person) })
                    let voicePage = AnyView(NavigationStack { VoicePage(name: "Nora", model: voice, playback: SPK1RenderTests.SilentPlayback(), now: now) })
                    for (page, root) in [("person", personPage), ("voice", voicePage)] {
                        let label = "\(page)-\(pose)-\(font)-\(color)"
                        let content = root.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type).preferredColorScheme(scheme)
                        try await LiveAccessibility.host(content, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                            view.window?.overrideUserInterfaceStyle = scheme == .light ? .light : .dark
                            try await Task.sleep(for: .milliseconds(600))
                            try capture(view, label + "-top")
                            if page == "person" {
                                // Person profile refinement (decision 1): the person page has one review row; the clips
                                // themselves are reviewed on the Voice page it opens.
                                try await revealReview(view) { $0.hasPrefix("5 clips might be Nora") }
                                try capture(view, label + "-review")
                                let nodes = LiveAccessibility.elements(in: view)
                                XCTAssertTrue(nodes.contains { $0.label.hasPrefix("5 clips might be Nora") }, label)
                                XCTAssertFalse(nodes.contains { $0.label == "That’s Nora" }, label)
                            } else {
                                try await revealReview(view)
                                try capture(view, label + "-review")
                                let nodes = LiveAccessibility.elements(in: view)
                                XCTAssertTrue(nodes.contains { $0.label == "That’s Nora" }, label)
                                XCTAssertTrue(nodes.contains { $0.label == "Not Nora" }, label)
                            }

                        }
                    }
                }
            }
        }
    }
    func testEverySuggestionShowsAndConfirmAllCoversThem() async throws {
        let (_, _, _, model) = try fixture(count: 15); await model.reload()
        XCTAssertEqual(model.checks.count, 15, "build 20261180: the whole backlog at once, not 12 at a time")
        let section = NavigationStack { List { VoiceReviewSection(name: "Nora", model: model, playback: nil, now: now) } }
        try await LiveAccessibility.host(section, size: .init(width: 466, height: 678)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label.hasPrefix("Confirm All 15") })
            XCTAssertTrue(nodes.contains { $0.label == "Select" }, "pick which voices to confirm")
            XCTAssertFalse(nodes.contains { $0.label == "Show More" })
        }
    }
    func testSharedReviewConfirmRejectShowMoreAndUndoButtons() async throws {
        let (_, _, _, model) = try fixture(); await model.reload()
        let store = try XCTUnwrap(model.store as? SpeakerStore)
        let check = try XCTUnwrap(store.suggestions(personID: model.personID).first)
        await model.confirm(check)
        // Confirming teaches the profile, so the list is asked again from the new voiceprint: it can shrink further.
        XCTAssertFalse(model.checks.contains { $0.id == check.id }, "the answered row leaves the list")
        XCTAssertLessThan(model.checks.count, 5)
        let undo = try XCTUnwrap(model.toasts.current?.undo)
        await undo()
        XCTAssertEqual(try store.suggestions(personID: model.personID).count, 5)
    }
}
