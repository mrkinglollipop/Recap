import XCTest
import SwiftUI
@testable import Recap

@MainActor final class VoiceEnrollmentRenderTests: XCTestCase {
    private let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ENR1-shots")
    private func capture(_ view: UIView, name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    private func scrollView(_ view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView($0) }.first
    }
    /// Scrolls to the real bottom, a page at a time. A List sizes rows it has not built yet by estimate, so the bottom is
    /// read again after every step: with more rows above the samples (#812 moved Name Automatically up) a bottom read
    /// once stopped short of the last rows.
    @discardableResult private func captureScrolledPages(_ rendered: UIView, name: String) async throws -> [LiveAccessibility.Node] {
        var visited = LiveAccessibility.elements(in: rendered)
        guard let scroll = scrollView(rendered) else { return visited }
        func bottom() -> CGFloat { max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom) }
        let step = max(200, scroll.bounds.height * 0.75)
        var page = 1
        while scroll.contentOffset.y < bottom() - 0.5, page <= 40 {
            scroll.setContentOffset(CGPoint(x: 0, y: min(bottom(), scroll.contentOffset.y + step)), animated: false)
            try await Task.sleep(for: .milliseconds(100))
            page += 1
            let last = scroll.contentOffset.y >= bottom() - 0.5
            try capture(rendered, name: name + (last ? "-bottom" : "-page-\(page)"))
            visited += LiveAccessibility.elements(in: rendered)
        }
        return visited
    }
    func testEveryEnrollmentStateBothThemesLargestTypeFoldedAndUnfolded() async throws {
        let states: [(String, VoiceEnrollmentModel.Stage)] = [
            ("tutorial-1", .tutorial), ("tutorial-2", .guidance), ("setup-chat", .ready), ("setup-passage", .ready), ("setup-place", .ready), ("setup-afternoon", .ready), ("setup-1-minute", .ready), ("setup-2-minutes", .ready), ("setup-pendant", .ready),
            ("recording-good", .recording), ("recording-passage", .recording), ("recording-quiet", .recording), ("recording-loud", .recording),
            ("paused", .paused), ("saving", .saving), ("done-partial", .done),
            ("short", .failed(VoiceEnrollmentError.tooShort(3).localizedDescription)),
            ("two-voices", .failed(VoiceEnrollmentError.multipleSpeakers.localizedDescription)),
            ("noisy", .failed(VoiceEnrollmentError.noisy.localizedDescription)),
            ("mic-denied", .failed("Microphone access is off. Allow it in Settings to record a voice sample.")),
            ("done-disconnected", .done)
        ]
        for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for (layout, size, horizontal) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
                for (type, dynamicType) in [("normal", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                    for (name, stage) in states {
                        let model = VoiceEnrollmentModel(personID: 1, name: "Dana", store: nil, stage: stage, pendantAvailable: name == "setup-pendant" ? true : nil)
                        model.elapsed = 14; model.savedSeconds = 14
                        model.level = name.contains("quiet") ? -55 : name.contains("loud") ? -2 : -20
                        if name == "setup-passage" || name == "recording-passage" { model.passage = 1 }
                        if name == "setup-pendant" { model.pendant = true }
                        if name == "setup-place" { model.passage = 2 }
                        if name == "setup-afternoon" { model.passage = 3 }
                        if name == "setup-1-minute" { model.length = 60 }
                        if name == "setup-2-minutes" { model.length = 120 }
                        let view = VoiceEnrollmentView(model: model).preferredColorScheme(scheme).environment(\.dynamicTypeSize, dynamicType)
                        try await LiveAccessibility.host(view, size: size, sizeClass: horizontal) { rendered in
                            try await Task.sleep(for: .milliseconds(100))
                            let stem = "\(name)-\(theme)-\(layout)-\(type)"
                            try capture(rendered, name: stem)
                            XCTAssertTrue(LiveAccessibility.elements(in: rendered).contains { $0.label == "Cancel" })
                            try await captureScrolledPages(rendered, name: stem)
                        }
                    }
                }
            }
        }
    }
    func testTutorialTransitionsAndProgressAccessibility() async throws {
        let model = VoiceEnrollmentModel(personID: 1, name: "Dana", store: nil, stage: .tutorial)
        try await LiveAccessibility.host(VoiceEnrollmentView(model: model), size: .init(width: 402, height: 874)) { rendered in
            XCTAssertTrue(try XCTUnwrap(LiveAccessibility.elements(in: rendered).first { $0.label == "Continue" }).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(model.stage, .guidance)
            XCTAssertTrue(try XCTUnwrap(LiveAccessibility.elements(in: rendered).first { $0.label == "Let’s do it" }).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(model.stage, .ready)
            model.stage = .recording; model.elapsed = 14
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(LiveAccessibility.elements(in: rendered).contains { $0.label == "Recording progress" })
            model.pause(); XCTAssertEqual(model.stage, .paused)
            model.pause(); XCTAssertEqual(model.stage, .recording)
        }
    }
    /// ENR1 audit: the check waits for the on-device model, which transcription or diarization can
    /// hold for minutes after the app opens. Cancel must stay usable instead of trapping the sheet.
    func testCancelStaysAvailableWhileTheCheckWaitsForTheModel() async throws {
        let lease = HeavyModelLease(), held = try await lease.acquire()
        let model = VoiceEnrollmentModel(personID: 1, name: "Dana", store: nil, stage: .recording, lease: lease)
        try await LiveAccessibility.host(VoiceEnrollmentView(model: model), size: .init(width: 402, height: 874)) { rendered in
            model.finish()
            XCTAssertEqual(model.stage, .saving)
            var waiting = 0
            for _ in 0..<100 { waiting = await lease.waitingCount; if waiting > 0 { break }; try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(waiting, 1)
            try await Task.sleep(for: .milliseconds(200))
            let cancel = try XCTUnwrap(LiveAccessibility.elements(in: rendered).first { $0.label == "Cancel" })
            XCTAssertFalse(cancel.traits.contains(.notEnabled), "Cancel is disabled while the sample waits for the model")
            XCTAssertTrue(LiveAccessibility.activate(cancel)) // the xmark toolbar Cancel (#1095) is a system bar button
            for _ in 0..<100 { waiting = await lease.waitingCount; if waiting == 0 { break }; try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(waiting, 0)
        }
        await lease.release(held)
        let stillHeld = await lease.isHeld
        XCTAssertFalse(stillHeld)
    }
    func testPersonEntryPointsSampleListAndOptionalCreation() async throws {
        let f = try VoiceEnrollmentTests().fixture()
        let person = try f.person("Dana")
        let store = SpeakerStore(database: f.db, now: { 1794670200000 })
        var vector = [Float](repeating: 0, count: 256); vector[0] = 1
        try store.enroll(personID: person, id: "first", sample: .init(pcm: Data(repeating: 1, count: 14 * 32000), embedding: vector, seconds: 14), start: 1, end: 14001)
        try store.enroll(personID: person, id: "second", sample: .init(pcm: Data(repeating: 2, count: 24 * 32000), embedding: vector, seconds: 24), start: 15000, end: 39000)
        defer { try? f.db.queue.close(); if let root = f.db.storageRoot { try? FileManager.default.removeItem(at: root) } }
        let people = PeopleTopicsModel(database: f.db); people.reload()
        let ask = AskCoordinator(database: f.db, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: f.db)))
        for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for (layout, size, horizontal) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
                for (type, dynamicType) in [("normal", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                    let suffix = "\(theme)-\(layout)-\(type)"
                    let personPage = NavigationStack { PersonPage(model: people, ask: ask, personID: person) }.preferredColorScheme(scheme).environment(\.dynamicTypeSize, dynamicType)
                    try await LiveAccessibility.host(personPage, size: size, sizeClass: horizontal) { rendered in
                        try await Task.sleep(for: .milliseconds(300))
                        try capture(rendered, name: "person-" + suffix)
                        let visited = try await captureScrolledPages(rendered, name: "person-" + suffix)
                        // Person profile refinement: the person page keeps one Voice row; recording moved to the Voice page.
                        XCTAssertTrue(visited.contains { $0.label.hasPrefix("Voice") })
                        XCTAssertFalse(visited.contains { $0.label.localizedCaseInsensitiveCompare("Record a voice sample") == .orderedSame })
                    }
                    let voiceModel = PersonVoiceModel(personID: person, store: store, name: "Dana")
                    let voicePage = NavigationStack { VoicePage(name: "Dana", model: voiceModel, playback: nil) }.preferredColorScheme(scheme).environment(\.dynamicTypeSize, dynamicType)
                    try await LiveAccessibility.host(voicePage, size: size, sizeClass: horizontal) { rendered in
                        await voiceModel.reload()
                        try await Task.sleep(for: .milliseconds(300))
                        let visited = try await captureScrolledPages(rendered, name: "voice-" + suffix)
                        XCTAssertTrue(visited.contains { $0.label.localizedCaseInsensitiveCompare("Record a voice sample") == .orderedSame })
                    }
                    let list = NavigationStack { List { VoiceSamplesSection(personID: person, name: "Dana", store: store) }.navigationTitle("Dana") }.preferredColorScheme(scheme).environment(\.dynamicTypeSize, dynamicType)
                    try await LiveAccessibility.host(list, size: size, sizeClass: horizontal) { rendered in
                        try await Task.sleep(for: .milliseconds(300))
                        try capture(rendered, name: "samples-" + suffix)
                        let visited = try await captureScrolledPages(rendered, name: "samples-" + suffix)
                        XCTAssertTrue(visited.contains { $0.label == "Voice samples" })
                    }
                    try await LiveAccessibility.host(AddPersonWithSample { _, _ in }.preferredColorScheme(scheme).environment(\.dynamicTypeSize, dynamicType), size: size, sizeClass: horizontal) { rendered in
                        try capture(rendered, name: "create-person-" + suffix)
                        XCTAssertTrue(LiveAccessibility.elements(in: rendered).contains { $0.label == "Add a voice sample (optional)" })
                    }
                }
            }
        }
    }

}
