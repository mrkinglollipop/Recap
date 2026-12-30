import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// Screens 6–7 use the production split view, live Select controls, native sheet and Undo toast.
@MainActor final class ORGBRenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact),
        ("unfolded", .init(width: 951, height: 669), .regular)]
    private var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ORGB-shots")
    }
    private func fixture() throws -> (QueueFixture, CollectionsModel, [RecapConversation], Int64) {
        let f = try QueueFixture()
        let today = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        for index in 0..<4 {
            let start = Int64((today + Double(12 - index) * 3600) * 1000)
            _ = try f.conversation([("Review the kitchen plans with Dana.", start, start + 600_000)])
        }
        var cards = try TranscriptRepository(database: f.database, root: f.uploads, rewriteAfterCommit: false).recapConversations().sorted { $0.start > $1.start }
        for index in cards.indices {
            cards[index].aiTitle = ORGBSample.titles[index]
            cards[index].aiGist = "Review the kitchen plans with Dana. Quotes arrive on Friday."
        }
        let model = CollectionsModel(database: f.database, toasts: FixToasts())
        let id = try model.store.create(name: "Kitchen remodel")
        _ = try model.store.add(conversations: Set(cards.compactMap(\.conversationID)), to: id)
        model.reload()
        return (f, model, cards, id)
    }
    private func nodes(_ view: UIView) -> [LiveAccessibility.Node] { LiveAccessibility.elements(in: view.window ?? view) }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        if let scroll = view as? UIScrollView { return [scroll] }
        return view.subviews.flatMap { scrolls($0) }
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(650)) }
    private func tap(_ label: String, in view: UIView) async throws {
        // HOM3: on Home, Select lives in the ⋯ menu; Home fixtures start selecting instead (`initialSelecting`).
        if label == "Select", !nodes(view).contains(where: { $0.label == label && $0.isButton }),
           nodes(view).contains(where: { $0.label == "Cancel" && $0.isButton }) { return }
        var match = nodes(view).first { $0.label == label && $0.isButton }
        for _ in 0..<4 where match == nil {
            try await settle(); match = nodes(view).first { $0.label == label && $0.isButton }
        }
        let node = try XCTUnwrap(match, "\(label): \(nodes(view))")
        if let button = node.object as? UIControl {
            let event: UIControl.Event = button.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside
            button.sendActions(for: event)
        } else {
            XCTAssertTrue(node.object.accessibilityActivate(), "\(label): \(type(of: node.object))")
        }
        try await settle()
    }
    private func tapCard(_ title: String, in view: UIView) async throws {
        for _ in 0..<16 {
            if let node = nodes(view).first(where: { $0.label.contains(title) && $0.isButton }) {
                XCTAssertTrue(node.object.accessibilityActivate(), title)
                try await settle(); return
            }
            // Offscreen split hosting reports both origins at zero; the list is the narrower scroll surface.
            let list = try XCTUnwrap(scrolls(view).filter { $0.bounds.width > 200 && $0.bounds.height > 200 && $0.contentSize.height > $0.bounds.height }.min {
                $0.bounds.width < $1.bounds.width
            })
            list.setContentOffset(CGPoint(x: 0, y: min(list.contentOffset.y + list.bounds.height * 0.7, list.contentSize.height - list.bounds.height)), animated: false)
            try await settle()
        }
        XCTFail("Missing card: \(title); scrolls=\(scrolls(view).map { "\(type(of: $0)): frame=\($0.convert($0.bounds, to: view)), content=\($0.contentSize), offset=\($0.contentOffset)" }); nodes=\(nodes(view))")
    }
    private func top(_ view: UIView) async throws {
        for scroll in scrolls(view) { scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false) }
        try await settle()
    }
    private func capture(_ view: UIView, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let elements = nodes(view)
        try elements.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
        let geometry: [[String: Any]] = elements.map { node in
            let f = node.object.accessibilityFrame
            return ["AXLabel": node.label, "selected": node.isSelected, "type": node.isButton ? "Button" : "StaticText", "frame": ["x": f.minX, "y": f.minY, "width": f.width, "height": f.height]]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: .prettyPrinted).write(to: folder.appendingPathComponent(name + "-ax.json"))
    }
    func testSelectScreensFoldedDefaultAndAX5() async throws {
        try await renderSelectScreens(poses.filter { $0.2 == .compact }, sizes: [("default", .large), ("ax5", .accessibility5)])
    }
    func testSelectScreensUnfoldedDefault() async throws {
        try await renderSelectScreens(poses.filter { $0.2 == .regular }, sizes: [("default", .large)])
    }
    func testSelectScreensUnfoldedAX5() async throws {
        try await renderSelectScreens(poses.filter { $0.2 == .regular }, sizes: [("ax5", .accessibility5)])
    }
    private func renderSelectScreens(_ poses: [(String, CGSize, UserInterfaceSizeClass)], sizes: [(String, DynamicTypeSize)]) async throws {
        for (pose, size, cls) in poses {
            for (font, type) in sizes {
                for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    for inCollection in [false, true] {
                        let (f, model, cards, id) = try fixture(); _ = f
                        let root = RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: false, needsPairing: false,
                                              fixer: ConversationFixer(actions: .init(combine: { _, _ in .init(id: 1) }, separate: { _, _ in .init(id: 2) },
                                                                                      markNotConversation: { _, _ in .init(id: 3) }, undo: { _ in },
                                                                                      joins: { _, _ in [] }), toasts: FixToasts()),
                                              initialCollectionID: inCollection ? id : nil, initialSelecting: !inCollection,
                                              initialSelection: cls == .regular ? cards[0].id : nil)
                            .environment(\.collections, model).environment(\.horizontalSizeClass, cls)
                            .environment(\.dynamicTypeSize, type).preferredColorScheme(scheme)
                        try await LiveAccessibility.host(root, size: size, sizeClass: cls == .regular ? .regular : .compact) { view in
                            view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                            try await settle()
                            try await tap("Select", in: view)
                            let action = inCollection ? "Remove from Folder" : "Add to Folder"
                            let emptyAction = try XCTUnwrap(nodes(view).first { $0.label == action && $0.isButton })
                            XCTAssertTrue(emptyAction.traits.contains(.notEnabled), "No action without a selection")
                            let chosen = inCollection ? [cards[1]] : Array(cards.prefix(3))
                            let count = chosen.count
                            for card in chosen { try await tapCard(card.title, in: view) }
                            let selected = try XCTUnwrap(nodes(view).first { $0.label.contains(chosen.last!.title) && $0.isButton })
                            XCTAssertTrue(selected.isSelected)
                            if cls == .regular {
                                XCTAssertTrue(nodes(view).contains { $0.label == cards[0].title && $0.isHeader }, "Selecting other cards keeps the open recap beside the list")
                            }
                            XCTAssertGreaterThanOrEqual(selected.object.accessibilityFrame.height, 44)
                            try await top(view)
                            XCTAssertTrue(nodes(view).contains { $0.label == "\(count) Selected" })
                            let button = try XCTUnwrap(nodes(view).first { $0.label == action && $0.isButton })
                            XCTAssertFalse(button.traits.contains(.notEnabled))
                            // UIKit owns native toolbar geometry (36 pt on the Duo). Content cards retain 44 pt targets.
                            XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 32)
                            // Select and Combine: two or more checked conversations can be combined in one step.
                            let combine = try XCTUnwrap(nodes(view).first { $0.label == "Combine" && $0.isButton }, "\(pose)-\(font)-\(appearance): \(nodes(view))")
                            XCTAssertEqual(combine.traits.contains(.notEnabled), count < 2)
                            try capture(view, "\(inCollection ? "7-select-in-collection" : "6-select")-\(pose)-\(font)-\(appearance)")
                            try await tap("Cancel", in: view)
                            XCTAssertFalse(nodes(view).contains { $0.label.hasSuffix(" Selected") })
                        }
                    }
                }
            }
        }
    }
    func testLiveSelectionSheetAddsThreeAndUndoPreservesExistingMember() async throws {
        let (f, model, cards, id) = try fixture(); _ = f
        let added = Set(cards.prefix(3).compactMap(\.conversationID))
        _ = try model.store.remove(conversations: added, from: id); model.reload()
        let existing = try XCTUnwrap(cards.last?.conversationID)
        let root = RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: false, needsPairing: false, initialSelecting: true).environment(\.collections, model)
        try await LiveAccessibility.host(root, size: .init(width: 466, height: 678)) { view in
            try await settle(); try await tap("Select", in: view)
            for card in cards.prefix(3) { try await tapCard(card.title, in: view) }
            try await tap("Add to Folder", in: view)
            try await tap("Kitchen remodel", in: view)
            XCTAssertEqual(Set(try model.store.members(collection: id)), added.union([existing]))
            XCTAssertEqual(model.toasts.current?.title, "Filed 3 in Kitchen remodel")
            // Organize part 1: folders live in the Files tab; from Home, the recap's filed line opens the folder.
            try await tapCard(cards[0].title, in: view)
            try await tap("Kitchen remodel", in: view)
            XCTAssertTrue(nodes(view).contains { $0.label == "Kitchen remodel" }, "the folder page: \(nodes(view))")
            // Storage and visible cards agree on the folder page.
            XCTAssertTrue(nodes(view).contains { $0.label.contains(cards[0].title) && $0.isButton })
            try await tap("Undo", in: view)
            XCTAssertEqual(try model.store.members(collection: id), [existing])
            XCTAssertFalse(nodes(view).contains { $0.label.contains(cards[0].title) && $0.isButton })
            XCTAssertTrue(nodes(view).contains { $0.label.contains(cards[3].title) && $0.isButton })
            try await tap("Select", in: view)
            try await tapCard(cards[3].title, in: view)
            try await tap("Remove from Folder", in: view)
            XCTAssertEqual(try model.store.members(collection: id), [])
            XCTAssertEqual(model.toasts.current?.title, "Removed 1 from Kitchen remodel")
            try capture(view, "removed-toast-folded-default")
            try await tap("Undo", in: view)
            XCTAssertEqual(try model.store.members(collection: id), [existing])
        }
    }
}
