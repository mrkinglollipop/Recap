import XCTest
import SwiftUI
@testable import Recap

/// RUL-B: the Shortcuts-style Recording Rules screens (list, New Rule, trigger, rule, Add Action) hosted in a live
/// UIKit window at the Duo's folded (466 × 678) and unfolded (951 × 669) sizes, at default and the largest Dynamic
/// Type, light and dark. Each capture writes a PNG and the live accessibility tree to RULB-shots/, and the test
/// reads the tree back for the controls the owner needs. Analog: RecordingRulesRenderTests (SCH).
@MainActor final class RULBRenderTests: XCTestCase {
    private func waitForLayout() async throws { try await Task.sleep(for: .milliseconds(450)) }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
    }
    private func capture(_ view: UIView, name: String, folder shots: String = "RULB-shots") throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(shots)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view)
            .map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame) disabled=\($0.traits.contains(.notEnabled))" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    /// Scrolls the long lists down until an element whose label starts with `label` is in the live tree.
    private func reveal(_ label: String, in view: UIView) async throws {
        for _ in 0..<20 {
            if LiveAccessibility.elements(in: view).contains(where: { $0.label.hasPrefix(label) }) { return }
            for scroll in scrolls(view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)), animated: false)
            }
            try await waitForLayout()
        }
    }
    private func node(_ label: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, "\(label) missing", file: file, line: line)
    }
    /// Rows combine their tile, name and trailing note, so match on the name.
    private func row(_ title: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label.hasPrefix(title) }, "\(title) missing", file: file, line: line)
    }
    /// A row that is also a button: the rule screen shows the rule's headline as plain text above its When button.
    private func buttonRow(_ title: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label.hasPrefix(title) && $0.isButton }, "\(title) button missing", file: file, line: line)
    }
    private func disabled(_ node: LiveAccessibility.Node) -> Bool { node.traits.contains(.notEnabled) }
    /// Bar buttons can publish a beat after the content when the size class changes.
    private func bar(_ label: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) async throws -> LiveAccessibility.Node {
        for _ in 0..<10 {
            if let found = LiveAccessibility.elements(in: view).first(where: { $0.label == label }) { return found }
            try await Task.sleep(for: .milliseconds(200))
        }
        return try node(label, in: view, file: file, line: line)
    }

    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private static let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]
    private static let schemes: [(String, ColorScheme)] = [("light", .light), ("dark", .dark)]

    /// Every pose × type × scheme, with the capture name's suffix.
    private func each(_ body: (String, CGSize, UserInterfaceSizeClass, DynamicTypeSize, ColorScheme) async throws -> Void) async throws {
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                for (look, scheme) in Self.schemes {
                    try await body("\(pose)-\(font)-\(look)", size, sizeClass, type, scheme)
                }
            }
        }
    }
    private func host<V: View>(_ view: V, _ size: CGSize, _ sizeClass: UserInterfaceSizeClass, _ type: DynamicTypeSize, _ scheme: ColorScheme,
                               body: (UIView) async throws -> Void) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(scheme)
        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
            view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await waitForLayout(); try await body(view)
        }
    }

    private let home = PlaceRule(name: "Home", latitude: 40.75, longitude: -73.98, radius: 200)
    private func sampleStore() -> RecordingRuleStore {
        let store = RecordingRuleStore(defaults: UserDefaults(suiteName: "RULBRender.\(UUID().uuidString)")!)
        store.save(RecordingRule(effect: .recordOnly, condition: .time(TimeWindowRule(weekdays: Set(2...6), start: 540, end: 1020))))
        store.save(RecordingRule(effect: .dontRecord, condition: .place(home)))
        store.save(RecordingRule(effect: .dontRecord, condition: .calendar(CalendarRule(
            calendarIDs: ["work"], calendarTitles: ["Work"], titleWord: "", leadMinutes: 5, tailMinutes: 5))))
        store.save(RecordingRule(enabled: false, effect: .recordOnly, condition: .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "Meeting", leadMinutes: 5, tailMinutes: 5))))
        return store
    }

    /// Screen 1.
    func testRulesListAndEmptyState() async throws {
        let store = sampleStore()
        try await each { name, size, sizeClass, type, scheme in
            try await host(NavigationStack { RecordingRulesView(store: store, calendarSource: FakeRuleCalendar()) }, size, sizeClass, type, scheme) { view in
                try capture(view, name: "1-rules-" + name)
                XCTAssertTrue(try node("New Routine", in: view).isButton)
                // Each rule saved before routines is a one-step routine card named by its trigger.
                try await reveal("Home, Don’t record", in: view)
                let home = try node("Home, Don’t record", in: view)
                XCTAssertTrue(home.isButton)
                XCTAssertGreaterThanOrEqual(home.object.accessibilityFrame.height, 44)
                // The card's switch is labelled with the routine's name and carries its state.
                XCTAssertEqual(try node("Home", in: view).object.accessibilityValue, "1")
                try await reveal("Meeting, Off", in: view)
                XCTAssertEqual(try node("Meeting", in: view).object.accessibilityValue, "0")
                try await reveal("Don’t record wins when routines disagree. Pause and Resume hold until the next change.", in: view)
                try capture(view, name: "1-rules-end-" + name)
            }
            let empty = RecordingRuleStore(defaults: UserDefaults(suiteName: "RULBEmpty.\(UUID().uuidString)")!)
            try await host(NavigationStack { RecordingRulesView(store: empty, calendarSource: nil) }, size, sizeClass, type, scheme) { view in
                try await reveal("No Routines", in: view)
                try capture(view, name: "1-rules-empty-" + name)
                XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("No Routines") })
            }
            // The routine builder, opened from the Gym idea: two steps under one name, then Add Step.
            let gym = RoutineDraft(routine: RoutineIdea.all.first { $0.id == "gym" }!.routine(), isNew: true)
            try await host(RoutineEditor(draft: gym, calendarSource: FakeRuleCalendar(), onSave: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "1-routine-" + name)
                XCTAssertNotNil(try node("Step 1", in: view))
                try await reveal("Add Step", in: view)
                XCTAssertTrue(try node("Add Step", in: view).isButton)
                try capture(view, name: "1-routine-end-" + name)
            }
        }
    }

    /// Screen 2: today's three triggers work; the others are not listed at all.
    func testNewRuleTriggerList() async throws {
        try await each { name, size, sizeClass, type, scheme in
            try await host(RecordingRuleEditor(draft: RuleDraft(), calendarSource: nil, onSave: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "2-new-rule-" + name)
                XCTAssertNotNil(try node("Cancel", in: view))
                for live in ["Time of Day", "Calendar Event", "Place", "Focus"] {
                    try await reveal(live, in: view)
                    let pick = try row(live, in: view)
                    XCTAssertTrue(pick.isButton, live)
                    XCTAssertFalse(disabled(pick), live)
                    XCTAssertGreaterThanOrEqual(pick.object.accessibilityFrame.height, 44, live)
                }
                // Triggers that don't work yet are absent, and so are their group headers. Pendant Connection and Battery (#642) and
                // A Recap Is Written (#644) are live now, so their Pendant and Conversations headers show; Focus brings the iPhone header.
                for absent in ["Pendant Charging", "A Conversation Ends", "A Tag Is Added",
                               "CarPlay", "Bluetooth", "Needs Tags", "Coming soon"] {
                    XCTAssertNil(LiveAccessibility.elements(in: view).first { $0.label.contains(absent) }, "\(absent) is listed")
                }
                try capture(view, name: "2-new-rule-end-" + name)
            }
        }
    }

    /// Screen 3, for each live trigger: today's editor, the moments (all three work since RUL-C), Only if. Let Me Know is on
    /// the rule screen, not here.
    func testTriggerScreens() async throws {
        let store = sampleStore()
        let calendars = FakeRuleCalendar()
        var office = RecordingRule(trigger: RuleTrigger(thing: .place(home), moment: .while), conditions: [.days(Set(2...6))], actions: [])
        office.trigger.thing = .place(PlaceRule(name: "Office", latitude: 40.70, longitude: -74.01, radius: 200))
        try await each { name, size, sizeClass, type, scheme in
            for (kind, draft) in [("place", RuleDraft(rule: office, isNew: true)), ("time", RuleDraft(kind: .time)), ("calendar", RuleDraft(rule: store.rules[2], isNew: true))] {
                try await host(RecordingRuleEditor(draft: draft, calendarSource: calendars, onSave: { _ in }), size, sizeClass, type, scheme) { view in
                    try capture(view, name: "3-trigger-\(kind)-" + name)
                    _ = try await bar("Cancel", in: view)
                    let next = try await bar("Next", in: view)
                    XCTAssertTrue(next.isButton)
                    XCTAssertFalse(disabled(next), "\(kind) Next is enabled")
                    switch kind {
                    case "time":
                        XCTAssertTrue(try node("Monday", in: view).isSelected)
                        XCTAssertFalse(try node("Sunday", in: view).isSelected)
                        XCTAssertGreaterThanOrEqual(try node("Monday", in: view).object.accessibilityFrame.width, 44)
                    case "calendar":
                        XCTAssertTrue(try node("Work", in: view).isSelected)
                    default:
                        XCTAssertNotNil(try node("Use current location", in: view))
                    }
                    let whileTitle = kind == "place" ? "While There" : kind == "time" ? "During" : "While On"
                    try await reveal(whileTitle, in: view)
                    XCTAssertTrue(try row(whileTitle, in: view).isSelected)
                    let arrive = try row(kind == "place" ? "Arrive" : kind == "time" ? "At Start" : "Starts", in: view)
                    XCTAssertFalse(disabled(arrive), arrive.label)
                    XCTAssertFalse(arrive.label.contains("Coming soon"), arrive.label)
                    if kind == "place" {
                        try await reveal("Days", in: view)
                        XCTAssertTrue(try row("Days", in: view).isButton)
                    }
                    try await reveal("Add Condition", in: view)
                    XCTAssertTrue(try row("Add Condition", in: view).isButton)
                    // Let Me Know lives on the rule screen, not here, and a While rule has none yet.
                    XCTAssertNil(LiveAccessibility.elements(in: view).first { $0.label.hasPrefix("Let Me Know") }, "Let Me Know is not on the trigger screen")
                    try capture(view, name: "3-trigger-\(kind)-end-" + name)
                }
            }
        }
    }

    /// Screen 4: When row, action blocks with a token, Add Action, Cancel and Save.
    func testRuleScreen() async throws {
        let rule = RecordingRule(trigger: RuleTrigger(thing: .place(home), moment: .while), conditions: [.days(Set(2...6))],
                                 actions: [.dontRecord, .keepPrivate(.noCloudAI)])
        try await each { name, size, sizeClass, type, scheme in
            try await host(RecordingRuleEditor(draft: RuleDraft(rule: rule, isNew: false), calendarSource: nil, onSave: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "4-rule-" + name)
                _ = try await bar("Cancel", in: view)
                let save = try await bar("Save", in: view)
                XCTAssertTrue(save.isButton)
                XCTAssertFalse(disabled(save))
                let when = try buttonRow("While I’m at Home", in: view)
                XCTAssertTrue(when.isButton)
                XCTAssertTrue(when.label.contains("Weekdays"), when.label)
                try await reveal("Don’t record", in: view)
                XCTAssertNotNil(try row("Don’t record", in: view))
                try await reveal("Keep private", in: view)
                let token = try node("Keep private", in: view)
                XCTAssertTrue(token.isButton)
                XCTAssertEqual(token.object.accessibilityValue, "No cloud AI")
                XCTAssertGreaterThanOrEqual(token.object.accessibilityFrame.height, 44)
                try await reveal("Add Action", in: view)
                XCTAssertTrue(try node("Add Action", in: view).isButton)
                try capture(view, name: "4-rule-end-" + name)
            }
        }
        // A new rule with no action yet cannot be saved.
        var fresh = try XCTUnwrap(RuleTriggerKind.time.newRule)
        fresh.conditions = []
        try await host(RecordingRuleEditor(draft: RuleDraft(rule: fresh, isNew: false), calendarSource: nil, onSave: { _ in }), CGSize(width: 466, height: 678), .compact, .large, .light) { view in
            let save = try await bar("Save", in: view)
            XCTAssertTrue(disabled(save))
        }
    }

    /// Screen 5: on a While rule, the two recording stretches work; the moment actions are greyed for the moment
    /// (RUL-C made them live); Keep private and Transcribe with are not listed.
    func testAddActionSheet() async throws {
        try await each { name, size, sizeClass, type, scheme in
            try await host(RuleAddActionSheet(moment: .while, existing: [.dontRecord], pick: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "5-add-action-" + name)
                _ = try await bar("Cancel", in: view)
                // In list order, since reveal only scrolls down.
                for greyed in ["Start Recording", "Pause Recording For"] {
                    try await reveal(greyed, in: view)
                    let pick = try row(greyed, in: view)
                    XCTAssertTrue(disabled(pick) && !pick.label.contains("Coming soon"), pick.label)
                }
                try await reveal("Only Record Then", in: view)
                let only = try row("Only Record Then", in: view)
                XCTAssertTrue(only.isButton)
                XCTAssertFalse(disabled(only))
                XCTAssertGreaterThanOrEqual(only.object.accessibilityFrame.height, 44)
                try await reveal("Don’t Record", in: view)
                let dont = try row("Don’t Record", in: view)
                XCTAssertTrue(disabled(dont) && dont.label.contains("Added"), dont.label)
                for absent in ["Keep Private", "Transcribe With", "Coming soon"] {
                    XCTAssertNil(LiveAccessibility.elements(in: view).first { $0.label.contains(absent) }, "\(absent) is listed")
                }
                try await reveal("Greyed actions need a “when” rule.", in: view)
                try capture(view, name: "5-add-action-end-" + name)
            }
        }
    }

    // MARK: RUL-C, When rules (RULC-shots/: folded and unfolded, default and largest type, light; the dark pass above
    // already covers these screens' shared views)

    /// Screen 3 with Arrive picked, and the rule screen and Add Action offer the moment actions.
    func testWhenRuleScreens() async throws {
        let office = PlaceRule(name: "Office", latitude: 40.70, longitude: -74.01, radius: 200)
        let rule = RecordingRule(trigger: RuleTrigger(thing: .place(office), moment: .starts), conditions: [.days(Set(2...6))],
                                 actions: [.start, .bookmark, .pauseFor(CapturePauseLength.fifteenMinutes.rawValue)], notify: true)
        let light = Self.poses.flatMap { pose in Self.types.map { (pose, $0) } }
        for ((pose, size, sizeClass), (font, type)) in light {
            let name = "\(pose)-\(font)-light", scheme = ColorScheme.light
            try await host(RecordingRuleEditor(draft: RuleDraft(rule: rule, isNew: true), calendarSource: nil, onSave: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "3-trigger-arrive-" + name, folder: "RULC-shots")
                try await reveal("Arrive", in: view)
                XCTAssertTrue(try row("Arrive", in: view).isSelected)
                try await reveal("Add Condition", in: view)
                XCTAssertTrue(try row("Add Condition", in: view).isButton)
                XCTAssertNil(LiveAccessibility.elements(in: view).first { $0.label.hasPrefix("Let Me Know") }, "Let Me Know is not on the trigger screen")
                try capture(view, name: "3-trigger-arrive-end-" + name, folder: "RULC-shots")
            }
            try await host(RecordingRuleEditor(draft: RuleDraft(rule: rule, isNew: false), calendarSource: nil, onSave: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "4-rule-when-" + name, folder: "RULC-shots")
                let save = try await bar("Save", in: view)
                XCTAssertFalse(disabled(save))
                let when = try buttonRow("When I arrive at Office", in: view)
                XCTAssertTrue(when.isButton)
                XCTAssertTrue(when.label.contains("Notify"), when.label)
                try await reveal("Start recording", in: view)
                XCTAssertNotNil(try row("Start recording", in: view))
                try await reveal("Pause recording for", in: view)
                let token = try XCTUnwrap(LiveAccessibility.elements(in: view).first {
                    $0.label == "Pause recording for" && $0.isButton
                }, "Pause length token missing")
                XCTAssertTrue(token.isButton)
                XCTAssertEqual(token.object.accessibilityValue, "15 minutes")
                try await reveal("Add Action", in: view)
                // A When rule offers Let Me Know; the pendant buzz choices stay hidden while nothing plays them.
                XCTAssertFalse(RuleDelivery.pendantBuzzShown)
                try await reveal("Let Me Know", in: view)
                XCTAssertNotNil(try row("Let Me Know", in: view))
                XCTAssertNil(LiveAccessibility.elements(in: view).first { $0.label.contains("Buzz") }, "Buzz choices are hidden")
                try capture(view, name: "4-rule-when-end-" + name, folder: "RULC-shots")
            }
            try await host(RuleAddActionSheet(moment: .starts, existing: [.start], pick: { _ in }), size, sizeClass, type, scheme) { view in
                try capture(view, name: "5-add-action-when-" + name, folder: "RULC-shots")
                for live in ["Stop Recording", "Pause Recording For", "Bookmark"] {
                    try await reveal(live, in: view)
                    let pick = try row(live, in: view)
                    XCTAssertTrue(pick.isButton && !disabled(pick), pick.label)
                    XCTAssertGreaterThanOrEqual(pick.object.accessibilityFrame.height, 44)
                }
                for greyed in ["Only Record Then", "Don’t Record"] {
                    try await reveal(greyed, in: view)
                    let pick = try row(greyed, in: view)
                    XCTAssertTrue(disabled(pick) && !pick.label.contains("Coming soon"), pick.label)
                }
                for absent in ["Keep Private", "Transcribe With", "Coming soon"] {
                    XCTAssertNil(LiveAccessibility.elements(in: view).first { $0.label.contains(absent) }, "\(absent) is listed")
                }
                try await reveal("Greyed actions need a “while” rule.", in: view)
                try capture(view, name: "5-add-action-when-end-" + name, folder: "RULC-shots")
            }
        }
        // A rule switched to Arrive with a While-only action left over cannot be saved, and says why.
        var leftover = rule; leftover.actions = [.dontRecord]
        try await host(RecordingRuleEditor(draft: RuleDraft(rule: leftover, isNew: false), calendarSource: nil, onSave: { _ in }), CGSize(width: 466, height: 678), .compact, .large, .light) { view in
            let save = try await bar("Save", in: view)
            XCTAssertTrue(disabled(save))
            try await reveal("Only Record Then and Don’t Record need a “while” rule.", in: view)
            try capture(view, name: "4-rule-misfit-folded-default-light", folder: "RULC-shots")
        }
    }
}
