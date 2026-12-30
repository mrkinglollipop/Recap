import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// TPLE + TIDEA: the friendlier template editor and the Ideas section, folded and unfolded, light and dark, saved to TPLE-shots
/// for review; plus Start From and Add Section through the rendered buttons.
@MainActor final class TPLERenderTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TPLE-shots")
    }
    private let classes = TemplateIdea(key: "calendar:maple street studio", anchor: .calendar(title: "Maple Street Studio"),
                                       conversationIDs: [3, 2, 1], days: 3, weekday: 1)
    private let dana = TemplateIdea(key: "people:12", anchor: .people(["Dana"]), conversationIDs: [6, 5, 4], days: 3, weekday: nil)

    private func shot(_ view: some View, _ name: String, size: CGSize, sizeClass: UIUserInterfaceSizeClass, scheme: ColorScheme,
                      expected: [String]) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let hosted = view.environment(\.horizontalSizeClass, sizeClass == .regular ? .regular : .compact).preferredColorScheme(scheme)
        try await LiveAccessibility.host(hosted, size: size, sizeClass: sizeClass) { view in
            view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for: .milliseconds(400))
            let labels = LiveAccessibility.elements(in: view.window ?? view).map(\.label)
            for text in expected { XCTAssertTrue(labels.contains { $0.contains(text) }, "\(name): \(text) in \(labels)") }
            let format = UIGraphicsImageRendererFormat(); format.scale = 2
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                _ = view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + ".png"))
        }
    }

    func testEditorAndIdeasRenderFoldedUnfoldedLightDark() async throws {
        let store = RecapTemplateStore(database: try RecapDatabase(path: ":memory:"))
        _ = try store.create(name: "Dictation", outline: "Ideas · Details · Questions")
        let model = RecapTemplatesModel(store: store, rules: RecordingRuleStore(defaults: UserDefaults(suiteName: "tple-" + UUID().uuidString)!))
        let ideas = TemplateIdeasModel(database: nil, items: [classes, dana])
        let blank = RecapTemplate(uid: "", name: "", outline: "", role: nil)
        let draft = TemplateIdeaDraft(name: "Class notes", headings: ["Topic", "Main points", "Practice: what to try this week", "Questions"],
                                      context: "Weekly classes at Maple Street Studio. Focus on the topic and what to practice.")
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 900), UIUserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                let suffix = "\(pose)-\(theme)"
                let list = TemplatesSettingsScreen(model: model, ideas: ideas, onDeviceOnly: false)
                let fromIdea = TemplateEditorScreen(template: blank, model: model, draft: draft.outline, isNew: true, nameDraft: draft.name, idea: classes)
                let new = TemplateEditorScreen(template: blank, model: model, isNew: true)
                if sizeClass == .regular {
                    for (label, editor) in [("idea", AnyView(fromIdea)), ("new", AnyView(new))] {
                        let split = NavigationSplitView(columnVisibility: .constant(.all)) {
                            list.navigationSplitViewColumnWidth(min: 290, ideal: 320, max: 350)
                        } detail: { NavigationStack { editor } }.navigationSplitViewStyle(.balanced)
                        try await shot(split, "\(label)-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme, expected: ["Ideas"])
                    }
                } else {
                    try await shot(NavigationStack { list }, "templates-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme,
                                   expected: ["Ideas", "Maple Street Studio", "Dana", "Sundays"])
                    try await shot(NavigationStack { fromIdea }, "idea-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme,
                                   expected: ["Template name", "Use for “Maple Street Studio” events", "Add Section"])
                    try await shot(NavigationStack { new }, "new-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme,
                                   expected: ["Start From", "Meeting", "Class or Sermon"])
                }
            }
        }
    }

    private func press(_ label: String, in view: UIView) async throws {
        let button = try XCTUnwrap(LiveAccessibility.elements(in: view.window ?? view).first { $0.isButton && $0.label.contains(label) }, label)
        XCTAssertTrue(LiveAccessibility.activate(button), label) // toolbar icon buttons (#1095) are system bar buttons
        try await Task.sleep(for: .milliseconds(300))
    }

    func testStartFromFillsAndSavesSectionsAsAnOutline() async throws {
        let store = RecapTemplateStore(database: try RecapDatabase(path: ":memory:"))
        let model = RecapTemplatesModel(store: store, rules: RecordingRuleStore(defaults: UserDefaults(suiteName: "tple-" + UUID().uuidString)!))
        let blank = RecapTemplate(uid: "", name: "", outline: "", role: nil)
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: blank, model: model, isNew: true) }, size: CGSize(width: 466, height: 1100)) { view in
            try await press("Meeting", in: view)
            try await press("Save", in: view)
        }
        let saved = try XCTUnwrap(model.templates.first { $0.name == "Meeting" })
        XCTAssertEqual(saved.headings, ["Decisions", "Action items", "Open questions"])
        XCTAssertEqual(RecapTemplates.context(saved.outline), "A meeting. Focus on what was decided and who does what.")
        // The section's "what goes here" line is stored as its note, which the recap writers read as emphasis.
        XCTAssertTrue(RecapTemplates.entries(saved.outline).contains("Action items: who does what, by when"))
        XCTAssertTrue(RecapTemplates.promptLine(saved.outline).contains("Action items: who does what, by when"))
        // The starter's icon comes with it, and goes when the template is deleted.
        XCTAssertEqual(model.look(saved).symbol, "person.3.fill")
        XCTAssertEqual(model.look(saved).color, RoutineColor.blue.rawValue)
        try model.delete(saved)
        XCTAssertNil(TemplateLooks.all(model.settings)[saved.uid])
    }

    func testTemplateIconsKeepAPictureAndFallBackToADefault() throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let custom = RecapTemplate(uid: "abc", name: "Class notes", outline: "Topic · Practice", role: nil)
        XCTAssertEqual(TemplateLooks.look(custom, in: TemplateLooks.all(settings)).symbol, "doc.text.fill")
        XCTAssertEqual(TemplateLooks.look(custom, in: [:]), TemplateLooks.look(custom, in: [:]), "The default is stable")
        TemplateLooks.set(IconLook(name: "Class notes", symbol: "book.fill", color: "purple", image: "x.png"), for: "abc", in: settings)
        let stored = TemplateLooks.look(custom, in: TemplateLooks.all(settings))
        XCTAssertEqual(stored.image, "x.png")
        XCTAssertEqual(stored.color, "purple")
        XCTAssertEqual(stored.name, "Class notes", "The name comes from the template, for Image Playground")
        TemplateLooks.set(nil, for: "abc", in: settings)
        XCTAssertNil(TemplateLooks.all(settings)["abc"])
    }

    func testEditingKeepsEachSectionsNote() async throws {
        let store = RecapTemplateStore(database: try RecapDatabase(path: ":memory:"))
        let model = RecapTemplatesModel(store: store, rules: RecordingRuleStore(defaults: UserDefaults(suiteName: "tple-" + UUID().uuidString)!))
        let created = try model.save(template: RecapTemplate(uid: "", name: "", outline: "", role: nil), name: "Class notes",
                                     outline: "Topic · Practice: what to try this week", isNew: true)
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: created, model: model) },
                                         size: CGSize(width: 466, height: 1100)) { view in
            XCTAssertTrue(LiveAccessibility.elements(in: view).map(\.label).contains("What goes here"))
            try await press("Save", in: view)
        }
        let saved = try XCTUnwrap(model.templates.first { $0.uid == created.uid })
        XCTAssertEqual(saved.headings, ["Topic", "Practice"])
        XCTAssertTrue(saved.outline.contains("Practice: what to try this week"))
    }

    func testWrittenSectionThatRepeatsItsNoteStillMatches() {
        let reply: ProviderJSON = .object(["intro": .string("Intro."), "sections": .array([
            .object(["heading": .string("Practice: what to try this week"), "points": .array([.object(["text": .string("Try it daily."), "lines": .array([])])])])])])
        let body = TemplateResults.validate(reply, headings: ["Topic", "Practice"], lines: [:])
        XCTAssertEqual(body?.sections.map(\.heading), ["Practice"])
    }

    func testSavingAnIdeaAddsItsRule() async throws {
        let store = RecapTemplateStore(database: try RecapDatabase(path: ":memory:"))
        let rules = RecordingRuleStore(defaults: UserDefaults(suiteName: "tple-" + UUID().uuidString)!)
        let model = RecapTemplatesModel(store: store, rules: rules)
        let blank = RecapTemplate(uid: "", name: "", outline: "", role: nil)
        try await LiveAccessibility.host(NavigationStack {
            TemplateEditorScreen(template: blank, model: model, draft: "Topic · Main points", isNew: true, nameDraft: "Class notes", idea: classes)
        }, size: CGSize(width: 466, height: 1100)) { view in
            try await press("Save", in: view)
        }
        let saved = try XCTUnwrap(model.templates.first { $0.name == "Class notes" })
        XCTAssertTrue(rules.rules.contains { PlaceTemplateRule.template(of: $0) == saved.uid })
    }
}
