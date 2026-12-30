import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// TPL-A: Settings › Templates and Edit Template, folded and unfolded, light and dark, default
/// and AX5, saved to TPLA-shots; plus Save/Cancel/Reset through the rendered buttons.
@MainActor final class TPLASettingsRenderTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TPLA-shots")
    }
    private func model() throws -> (RecapTemplatesModel, RecapTemplateStore) {
        let store = RecapTemplateStore(database: try RecapDatabase(path: ":memory:"))
        return (RecapTemplatesModel(store: store), store)
    }

    private func shot(_ view: some View, _ name: String, size: CGSize, sizeClass: UIUserInterfaceSizeClass,
                      scheme: ColorScheme, type: DynamicTypeSize, expected: [String]) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let hosted = view.environment(\.horizontalSizeClass, sizeClass == .regular ? .regular : .compact)
            .environment(\.dynamicTypeSize, type).preferredColorScheme(scheme)
        try await LiveAccessibility.host(hosted, size: size, sizeClass: sizeClass) { view in
            view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for: .milliseconds(400))
            // Rows below the fold (AX5) are read after scrolling each list to its end, as a person would.
            var labels = LiveAccessibility.elements(in: view.window ?? view).map(\.label)
            for scroll in Self.scrolls(view.window ?? view) {
                var steps = 0
                while steps < 20 {
                    let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                    guard scroll.contentOffset.y < bottom - 1 else { break }
                    let visible = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
                    scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + max(44, visible * 0.7))), animated: false)
                    scroll.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(100))
                    labels += LiveAccessibility.elements(in: view.window ?? view).map(\.label)
                    steps += 1
                }
                scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
            }
            for text in expected { XCTAssertTrue(labels.contains { $0.contains(text) }, "\(name): \(text) in \(labels)") }
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
            XCTAssertTrue(drawn, name)
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + ".png"))
        }
    }

    private static func scrolls(_ view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrolls($0) }
    }

    func testTemplatesAndEditorRenderFoldedUnfoldedLightDarkAndAX5() async throws {
        let (model, _) = try model()
        let conversation = try XCTUnwrap(model.templates.first { $0.role == .conversation })
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let suffix = "\(pose)-\(typeName)-\(theme)"
                    let list = TemplatesSettingsScreen(model: model, onDeviceOnly: false)
                    let editor = TemplateEditorScreen(template: conversation, model: model)
                    if sizeClass == .regular {
                        // As in the mocks: the list at left, the editor at right.
                        let split = NavigationSplitView(columnVisibility: .constant(.all)) {
                            list.navigationSplitViewColumnWidth(min: 290, ideal: 320, max: 350)
                        } detail: { NavigationStack { editor } }.navigationSplitViewStyle(.balanced)
                        try await shot(split, "templates-edit-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme, type: type,
                                       expected: ["Conversation recap", "Built In", "Edit Template"] + (type.isAccessibilitySize ? [] : ["Template context"]))
                    } else {
                        try await shot(NavigationStack { list }, "templates-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme, type: type,
                                       expected: ["New Recaps Use", "Conversation recap", RecapTemplates.autoDescription]
                                           // At AX5 the picker row pushes Nightly below the fold.
                                           + (type.isAccessibilitySize ? [] : ["Nightly recap", "Highlights · Decisions · People"]))
                        try await shot(NavigationStack { editor }, "edit-\(suffix)", size: size, sizeClass: sizeClass, scheme: scheme, type: type,
                                       expected: ["Edit Template", "Cancel", "Save"] + (type.isAccessibilitySize ? [] : ["Template context", "Add Section"]))
                    }
                }
            }
        }
        try await shot(NavigationStack { TemplatesSettingsScreen(model: model, onDeviceOnly: true) }, "templates-on-device-only",
                       size: CGSize(width: 466, height: 678), sizeClass: .compact, scheme: .light, type: .large,
                       expected: ["Nightly recaps require cloud processing"])
    }

    func testSettingsListsTemplates() async throws {
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let provider = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        try await LiveAccessibility.host(ProviderSettingsView(settings: provider, importModel: ImportsModel(sample: true), account: nil),
                                        size: CGSize(width: 466, height: 1400)) { view in
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("Templates") })
        }
    }

    private func press(_ label: String, in view: UIView) async throws {
        let button = try XCTUnwrap(LiveAccessibility.elements(in: view.window ?? view).first { $0.isButton && $0.label == label }, label)
        XCTAssertTrue(LiveAccessibility.activate(button), label) // toolbar icon buttons (#1095) are system bar buttons
        try await Task.sleep(for: .milliseconds(300))
    }

    func testSaveRejectsOverflowCancelDiscardsAndResetAppliesAfterSave() async throws {
        let (model, store) = try model()
        let conversation = try XCTUnwrap(model.templates.first { $0.role == .conversation })
        let size = CGSize(width: 466, height: 678)
        // Overflow: Save shows the limit and writes nothing; nothing is cut.
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: conversation, model: model, draft: String(repeating: "x", count: 401)) }, size: size) { view in
            try await press("Save", in: view)
            XCTAssertTrue(LiveAccessibility.elements(in: view.window ?? view).contains { $0.label.contains("Shorten") })
        }
        XCTAssertEqual(try store.template(.conversation).outline, RecapTemplates.conversationOutline)
        // A Unicode outline can exceed the byte limit while remaining under 400 characters.
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: conversation, model: model, draft: Array(repeating: String(repeating: "😀", count: 30), count: 5).joined(separator: " · ")) }, size: size) { view in
            try await press("Save", in: view)
            XCTAssertTrue(LiveAccessibility.elements(in: view.window ?? view).contains { $0.label.contains("a bit long") })
        }
        XCTAssertEqual(try store.template(.conversation).outline, RecapTemplates.conversationOutline)
        // Cancel discards an edit.
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: conversation, model: model, draft: "Ideas · Questions") }, size: size) { view in
            try await press("Cancel", in: view)
        }
        XCTAssertEqual(try store.template(.conversation).outline, RecapTemplates.conversationOutline)
        // Save applies.
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: conversation, model: model, draft: "Ideas · Questions") }, size: size) { view in
            try await press("Save", in: view)
        }
        XCTAssertEqual(try store.template(.conversation).outline, "Ideas · Questions")
        XCTAssertEqual(model.templates.first { $0.role == .conversation }?.outline, "Ideas · Questions")
        // Reset restores the built-in outline only once saved.
        let edited = try store.template(.conversation)
        // Tall enough that Reset, below the Context section (TPLCTX), is on screen and so in the tree.
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template: edited, model: model) }, size: CGSize(width: 466, height: 1100)) { view in
            try await press("Reset to Built-in Default", in: view)
            XCTAssertEqual(try store.template(.conversation).outline, "Ideas · Questions", "Reset is a draft until Save")
            try await press("Save", in: view)
        }
        XCTAssertEqual(try store.template(.conversation).outline, RecapTemplates.conversationOutline)
    }
}
