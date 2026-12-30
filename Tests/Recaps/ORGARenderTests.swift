import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// Actual production views, hosted in a live UIKit window, with PNG and AX geometry evidence.
@MainActor final class ORGARenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width:466,height:678), .compact), ("unfolded", .init(width:951,height:669), .regular)]
    private var folder: URL {
        URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ORGA-shots")
    }
    private func capture(_ view: UIView, _ name: String) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let image = UIGraphicsImageRenderer(size:view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in:view.bounds,afterScreenUpdates:true))
        }
        try XCTUnwrap(image.pngData()).write(to:folder.appendingPathComponent(name+".png"))
        let nodes = LiveAccessibility.elements(in:view.window ?? view)
        try nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") actions=\(($0.object.accessibilityCustomActions ?? []).map(\.name).joined(separator:"|")) frame=\($0.object.accessibilityFrame)" }
            .joined(separator:"\n").write(to:folder.appendingPathComponent(name+"-tree.txt"),atomically:true,encoding:.utf8)
        let geometry: [[String:Any]] = nodes.map { node in
            let f = node.object.accessibilityFrame
            return ["AXLabel":node.label,"type":node.isButton ? "Button" : "StaticText", "frame":["x":f.minX,"y":f.minY,"width":f.width,"height":f.height]]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options:.prettyPrinted).write(to:folder.appendingPathComponent(name+"-ax.json"))
    }
    private func host<V: View>(_ root: V, name:String, size:CGSize, cls:UserInterfaceSizeClass, type:DynamicTypeSize, scheme:ColorScheme, check:(UIView) async throws -> Void) async throws {
        try await LiveAccessibility.host(root.environment(\.horizontalSizeClass,cls).environment(\.dynamicTypeSize,type).preferredColorScheme(scheme),size:size,sizeClass:cls == .regular ? .regular : .compact) { view in
            view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for:.milliseconds(650))
            let surface = name.hasPrefix("5-add-") ? (view.window ?? view) : view
            try capture(surface,name); try await check(view)
        }
    }
    private func button(_ label: String, in view: UIView, minimum: CGFloat = 44) throws {
        let node = try XCTUnwrap(LiveAccessibility.elements(in:view.window ?? view).first { $0.label == label && $0.isButton }, label)
        // UIKit rectangle subtraction can report a 44-point frame as 43.99999999999997 or 43.999999999999986.
        XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height,minimum - 0.001,label)
    }
    private func fixture() throws -> (QueueFixture, CollectionsModel, PeopleTopicsModel, [RecapConversation], Int64) {
        let f = try QueueFixture()
        let start = Int64(Date().timeIntervalSince1970*1000)-300_000
        let a = try f.conversation([("Quartz comes in under budget if the island stays square.",start,start+20_000),
                                    ("Dana sends two quotes by Friday.",start+30_000,start+60_000)])
        let b = try f.conversation([("The sink can move without opening the floor.",start-3_600_000,start-3_540_000)])
        let store = CollectionsStore(database:f.database,now:{start})
        for name in ["Trip to Lisbon","Side project","Book club"] { try store.create(name:name) }
        let id = try store.create(name:"Kitchen remodel",adding:a); try store.add(conversation:b,to:id)
        try ConversationBookmarks.set(true,conversation:a,database:f.database)
        var cards = try TranscriptRepository(database:f.database,root:f.uploads,rewriteAfterCommit:false).recapConversations()
        for i in cards.indices {
            cards[i].aiTitle = cards[i].conversationID == a ? "Countertop quotes with Dana" : "Plumber walk-through"
            cards[i].aiGist = cards[i].conversationID == a ? "Quartz comes in under budget if the island stays square. Dana sends two quotes by Friday." : "The sink can move 30 cm without opening the floor. Start date is the 24th."
        }
        return (f,CollectionsModel(database:f.database,toasts:FixToasts()),PeopleTopicsModel(database:f.database),cards,id)
    }
    func testScreensOneThroughFiveAcrossWidthsTypeAndAppearance() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let (fixture,model,topics,cards,id) = try fixture()
        _ = fixture // retained through every host
        let fixer = ConversationFixer(actions:.init(combine:{_,_ in .init(id:1)},separate:{_,_ in .init(id:2)},markNotConversation:{_,_ in .init(id:3)},undo:{_ in},joins:{_,_ in []}),toasts:model.toasts)
        fixer.setBookmark = {_,_ in}
        let card = try XCTUnwrap(cards.first { $0.bookmarked })
        for (pose,size,cls) in poses { for (font,type) in [("default",DynamicTypeSize.large),("ax5",.accessibility5)] { for (appearance,scheme) in [("light",ColorScheme.light),("dark",.dark)] {
            let suffix = "\(pose)-\(font)-\(appearance)"
            let home = RecapsList(conversations:cards,updatedAt:nil,playback:nil,sample:false,needsPairing:false,fixer:fixer,initialSelection:cls == .regular ? card.id : nil)
                .environment(\.collections,model).environment(\.peopleTopics,topics)
            try await host(home,name:"1-home-"+suffix,size:size,cls:cls,type:type,scheme:scheme) { view in
                XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label.contains("Countertop quotes with Dana") })
                // Organize part 1: a filed row says so (the folder glyph in its time line; VoiceOver reads the count).
                let found = try await LiveAccessibility.reveal(in:view) { $0.label.contains("Countertop quotes with Dana") && $0.isButton }
                let row = try XCTUnwrap(found)
                XCTAssertTrue(row.label.hasSuffix(", In 1 folder"), "\(suffix) \(row.label)")
                XCTAssertFalse(LiveAccessibility.elements(in:view).contains { $0.isButton && ($0.label == "Collections" || $0.label == "Folders") },
                               "folders live in the Files tab, not Home's bar: \(suffix)")
            }
            let list = ORGARenderColumns(regular:cls == .regular, list:CollectionsView(model:model,open:{_ in},openBookmarks:{}), card:card, model:model)
            try await host(list,name:"2-collections-"+suffix,size:size,cls:cls,type:type,scheme:scheme) { view in
                XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label.contains("Kitchen remodel") && $0.label.contains("2 conversations") })
                try button("New Folder",in:view,minimum:0)
            }
            // The actual destination and cards in the existing split view.
            let page = RecapsList(conversations:cards,updatedAt:nil,playback:nil,sample:false,needsPairing:false,fixer:fixer,initialCollectionID:id,initialSelection:cls == .regular ? card.id : nil)
                .environment(\.collections,model).environment(\.peopleTopics,topics)
            try await host(page,name:"3-collection-"+suffix,size:size,cls:cls,type:type,scheme:scheme) { view in
                XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label.contains("Kitchen remodel") })
                let node = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label.contains("Countertop quotes with Dana") && $0.isButton })
                XCTAssertTrue((node.object.accessibilityCustomActions ?? []).map(\.name).contains("Remove from Folder"))
            }
            // As in mock 4, expose the actual menu content statically; offscreen hosting cannot long-press.
            let menu = NavigationStack { List { RecapsList(conversations:cards,updatedAt:nil,playback:nil,sample:false,onDelete:{_,_ in},fixer:fixer).holdMenu(card,collectionsModel:model,topicsModel:topics) }.navigationTitle(card.title) }
                .environment(\.collections,model).environment(\.peopleTopics,topics)
            try await host(menu,name:"4-hold-menu-"+suffix,size:size,cls:cls,type:type,scheme:scheme) { view in
                if !LiveAccessibility.elements(in:view).contains(where: { $0.label == "Add to Folder…" }) {
                    @MainActor func scrolls(_ node: UIView) -> [UIScrollView] {
                        (node as? UIScrollView).map { [$0] } ?? node.subviews.flatMap { scrolls($0) }
                    }
                    for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                        scroll.setContentOffset(CGPoint(x:0,y:max(0,scroll.contentSize.height-scroll.bounds.height)),animated:false)
                    }
                    try await Task.sleep(for:.milliseconds(300))
                    try capture(view,"4-hold-menu-scrolled-"+suffix)
                }
                try button("Add to Folder…",in:view)
            }
            let sheet = ORGARenderSheet(regular:cls == .regular, model:model, card:card, type:type)
            try await host(sheet,name:"5-add-"+suffix,size:size,cls:cls,type:type,scheme:scheme) { view in
                try button("Close",in:view,minimum:0)
                let checked = try XCTUnwrap(LiveAccessibility.elements(in:view.window ?? view).first { $0.label == "Kitchen remodel" && $0.isSelected })
                XCTAssertEqual(checked.object.accessibilityValue,"In folder")
                XCTAssertGreaterThanOrEqual(checked.object.accessibilityFrame.height,44)
            }
            let recap = NavigationStack { RecapView(conversation:card,playback:nil,fixer:fixer) }.environment(\.collections,model)
            try await host(recap,name:"recap-folder-"+suffix,size:size,cls:cls,type:type,scheme:scheme) { view in
                try button("Kitchen remodel",in:view)
                try button("More",in:view,minimum:0)
            }
        }}}
    }
    func testNavigationAndImmediateTicksUseLiveViews() async throws {
        let (fixture,model,topics,cards,id) = try fixture(); _ = fixture
        let card = try XCTUnwrap(cards.first { $0.bookmarked })
        let cid = try XCTUnwrap(card.conversationID)
        // Organize part 1: folders are the Files tab's list, the same split view as Home.
        let home = RecapsList(conversations:[],updatedAt:nil,playback:nil,sample:false,needsPairing:false,
                              allConversations:cards, library: FilesLibraryEntry())
            .environment(\.collections,model).environment(\.peopleTopics,topics)
        try await LiveAccessibility.host(home,size:.init(width:466,height:678),sizeClass:.compact) { view in
            @MainActor func tap(_ name: String) async throws {
                let tree = LiveAccessibility.elements(in:view).map { "\($0.description) \($0.object.accessibilityFrame)" }.joined(separator:" | ")
                let node = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label == name && $0.isButton },"\(name): \(tree)")
                XCTAssertTrue(LiveAccessibility.activate(node),"\(name) \(Swift.type(of:node.object))")
                try await Task.sleep(for:.milliseconds(650))
            }
            try await Task.sleep(for:.milliseconds(650))
            try await tap("Kitchen remodel, 2 conversations")
            let cardNode = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label.contains(card.title) && $0.isButton }, "Collection ignores Home's Bookmarked filter")
            XCTAssertTrue(cardNode.object.accessibilityActivate())
            try await Task.sleep(for:.milliseconds(650))
            try await tap("Kitchen remodel")
            XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label.contains(card.title) && $0.isButton }, "Folder line returns to its collection in the list column")
            let row = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label.contains(card.title) && $0.isButton })
            let add = try XCTUnwrap(row.object.accessibilityCustomActions?.first { $0.name == "Add to Folder…" })
            XCTAssertTrue(try XCTUnwrap(add.actionHandler)(add))
            try await Task.sleep(for:.milliseconds(650))
            let close = try XCTUnwrap(LiveAccessibility.elements(in:view.window ?? view).first { $0.label == "Close" && $0.isButton })
            XCTAssertTrue(close.isButton)
        }
        let sheet = ConversationCollectionsSheet(model:model,conversationID:cid)
        try await LiveAccessibility.host(sheet,size:.init(width:466,height:678),sizeClass:.compact) { view in
            try await Task.sleep(for:.milliseconds(500))
            let row = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label == "Kitchen remodel" && $0.isButton })
            XCTAssertTrue(row.object.accessibilityActivate())
            XCTAssertFalse(model.contains(cid,in:id))
            XCTAssertEqual(try model.store.members(collection:id).count,1)
            try await Task.sleep(for:.milliseconds(200))
            let unchecked = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label == "Kitchen remodel" && $0.isButton })
            XCTAssertEqual(unchecked.object.accessibilityValue,"Not in folder")
            XCTAssertTrue(unchecked.object.accessibilityActivate())
            XCTAssertTrue(model.contains(cid,in:id))
        }
    }
    func testImmediateMembershipCreationAndUndo() async throws {
        let (fixture,model,_,cards,id) = try fixture(); _ = fixture
        let cid = try XCTUnwrap(cards.first?.conversationID)
        model.remove(cid,from:id)
        XCTAssertFalse(model.contains(cid,in:id)); XCTAssertNotNil(model.toasts.current?.undo)
        let undo = try XCTUnwrap(model.toasts.current?.undo); await undo()
        XCTAssertTrue(model.contains(cid,in:id))
        let added = try XCTUnwrap(model.perform { try $0.create(name:"New folder",adding:cid) })
        XCTAssertTrue(model.contains(cid,in:added))
        model.perform { try $0.rename(added,to:"Kitchen remodel") }
        XCTAssertEqual(model.errorText,"That name is already in use.")
        model.toasts.dismiss()
    }

    /// The folder picker treats partial membership of a folded ongoing card as membership of the whole displayed card.
    /// Here the card's first part is in the folder only by its colour (the fixture files both of its conversations by
    /// hand, so the first comes out by hand first); the other fixture conversation stays filed by hand.
    func testFolderPickerRemovesEveryFoldedRow() async throws {
        let (fixture, model, _, cards, id) = try fixture(); _ = fixture
        let first = try XCTUnwrap(cards.first?.conversationID)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let second = try fixture.conversation([("continued", now, now + 10_000)])
        let folder = try XCTUnwrap(model.collection(id))
        _ = try model.store.remove(conversations: [first], from: id)
        let others = try model.store.filed(collection: id)
        XCTAssertFalse(others.contains(first))
        _ = try model.store.setColor(.red, collection: id)
        _ = try model.store.setTag(.red, true, conversations: [first])
        model.reload()

        let sheet = ConversationCollectionsSheet(model: model, conversations: [first, second])
        try await LiveAccessibility.host(sheet, size: .init(width: 466, height: 678), sizeClass: .compact) { view in
            try await Task.sleep(for: .milliseconds(500))
            let row = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == folder.name && $0.isButton })
            XCTAssertEqual(row.object.accessibilityValue, "In folder, tagged Red")
            XCTAssertTrue(row.object.accessibilityActivate())
            XCTAssertEqual(model.colorRemoval?.conversations, [first, second])
        }
        let removal = try XCTUnwrap(model.colorRemoval)
        model.confirm(removal)
        XCTAssertEqual(try model.store.tags(conversation: first), [])
        XCTAssertEqual(try model.store.tags(conversation: second), [])
        XCTAssertEqual(try model.store.members(collection: id), others, "only the card's rows leave the folder")
    }

    /// AskRoot is the common ancestor of recap detail reached from Home/Today, Files,
    /// People, search, Ask sheets, and either Duo column. Its value must exist before
    /// the first render; otherwise all of those paths can briefly build the reduced menu.
    /// An offscreen host cannot open a UIKit menu (activating ⋯ presents nothing here), so the recap's first render is
    /// checked by its filed line, which reads the same value, and the ⋯ menu's organize items (`ConversationOrganizeItems`,
    /// the content RecapView's menu builds) are shown statically, as the hold-menu check does. The screen tour opens the
    /// real menu.
    func testEveryRecapPresentationStartsWithFolderAndColourMenu() async throws {
        let (fixture, _, topics, cards, _) = try fixture()
        let model = try XCTUnwrap(AskRoot.makeCollectionsModel(database: fixture.database))
        let card = try XCTUnwrap(cards.first)
        let fixer = ConversationFixer(actions: .init(combine: { _, _ in .init(id: 1) }, separate: { _, _ in .init(id: 2) },
                                                     markNotConversation: { _, _ in .init(id: 3) }, undo: { _ in }, joins: { _, _ in [] }),
                                      toasts: model.toasts)

        try await LiveAccessibility.host(
            NavigationStack { RecapView(conversation: card, playback: nil, fixer: fixer) }
                .environment(\.collections, model),
            size: .init(width: 466, height: 678), sizeClass: .compact
        ) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains("Kitchen remodel"), "the first render has the folders: " + labels.joined(separator: " | "))
            XCTAssertTrue(labels.contains("More"), labels.joined(separator: " | "))
        }
        var asked: [String] = []
        let items = NavigationStack {
            List {
                ConversationOrganizeItems(conversation: card, fixer: fixer, collections: model, topics: topics,
                                          addToFolder: { asked.append("folder") }, moveToTopic: { asked.append("topic") },
                                          colour: { asked.append("color") })
            }
        }
        try await LiveAccessibility.host(items, size: .init(width: 466, height: 678), sizeClass: .compact) { view in
            let nodes = LiveAccessibility.elements(in: view)
            let labels = nodes.map(\.label).joined(separator: " | ")
            let folder = try XCTUnwrap(nodes.first { $0.label == "Add to Folder…" && $0.isButton }, labels)
            let colour = try XCTUnwrap(nodes.first { $0.label == "Color" && $0.isButton }, labels)
            XCTAssertEqual(colour.object.accessibilityValue, "No color")
            XCTAssertTrue(LiveAccessibility.activate(folder))
            XCTAssertTrue(LiveAccessibility.activate(colour))
            XCTAssertEqual(asked, ["folder", "color"])
        }
    }

    /// The Colour sheet: one row of the seven dots, each a named 44-point target, Red first; a tap tags the card.
    func testColourSheetRowNamesEveryDotAndTagsOnTap() async throws {
        let (fixture, model, _, cards, _) = try fixture(); _ = fixture
        let rows = try Set(XCTUnwrap(cards.first).rowIDs)
        for (pose, size, cls) in poses {
            try await host(TagSheet(model: model, conversations: rows), name: "color-sheet-\(pose)", size: size, cls: cls,
                           type: .large, scheme: .light) { view in
                let nodes = LiveAccessibility.elements(in: view)
                let labels = nodes.map(\.label).joined(separator: " | ")
                let dots = try ColorTag.allCases.map { tag in
                    try XCTUnwrap(nodes.first { $0.label == model.tagName(tag) && $0.isButton }, "\(tag) in \(pose): \(labels)")
                }
                XCTAssertEqual(dots.map(\.label), ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Grey"])
                for dot in dots {
                    XCTAssertEqual(dot.object.accessibilityValue, "Not tagged", dot.label)
                    XCTAssertGreaterThanOrEqual(dot.object.accessibilityFrame.width, 44 - 0.001, dot.label)
                    XCTAssertGreaterThanOrEqual(dot.object.accessibilityFrame.height, 44 - 0.001, dot.label)
                }
                let frames = dots.map(\.object.accessibilityFrame)
                XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { abs($0.midY - $1.midY) < 1 && $0.maxX <= $1.minX + 0.001 },
                              "one row, left to right: \(frames)")
                XCTAssertTrue(nodes.contains { $0.label == "No color" }, labels)
            }
        }
        // Large text, folded: the seven dots overflow the row, so it must scroll sideways. Grey starts cut off by the
        // row's edge and is whole once the row is scrolled to its end.
        try await host(TagSheet(model: model, conversations: rows), name: "color-sheet-folded-ax5", size: poses[0].1, cls: .compact,
                       type: .accessibility5, scheme: .light) { view in
            @MainActor func scrolls(_ node: UIView) -> [UIScrollView] {
                (node as? UIScrollView).map { [$0] } ?? node.subviews.flatMap { scrolls($0) }
            }
            @MainActor func grey() throws -> CGRect {
                try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Grey" && $0.isButton }).object.accessibilityFrame
            }
            let scroll = try XCTUnwrap(scrolls(view).first { $0.contentSize.width > $0.bounds.width + 1 },
                                       "the color row does not overflow at the largest text size")
            let visible = scroll.convert(scroll.bounds, to: nil).insetBy(dx: -1, dy: -1)
            let before = try grey()
            XCTAssertFalse(visible.contains(before), "Grey should start cut off by the row's edge: \(before) in \(visible)")
            let end = scroll.contentSize.width + scroll.adjustedContentInset.right - scroll.bounds.width
            scroll.setContentOffset(CGPoint(x: end, y: scroll.contentOffset.y), animated: false)
            try await Task.sleep(for: .milliseconds(300))
            let after = try grey()
            XCTAssertTrue(visible.contains(after), "Grey is not whole after scrolling the row to its end: \(after) in \(visible)")
            XCTAssertGreaterThanOrEqual(after.width, 44 - 0.001)
        }
        try await LiveAccessibility.host(TagSheet(model: model, conversations: rows), size: .init(width: 466, height: 678)) { view in
            let red = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Red" && $0.isButton })
            XCTAssertTrue(LiveAccessibility.activate(red))
        }
        XCTAssertTrue(rows.allSatisfy { model.filing.hasTag(.red, $0) }, "a tap on Red tags the card")
        model.toasts.dismiss()
    }
}

/// Production views in a split layout, including a real native form-sheet presentation.
private struct ORGARenderColumns<Content: View>: View {
    let regular: Bool
    let list: Content
    let card: RecapConversation
    let model: CollectionsModel
    var body: some View {
        if regular {
            NavigationSplitView(columnVisibility:.constant(.all)) {
                NavigationStack { list }
            } detail: { NavigationStack { RecapView(conversation:card,playback:nil).environment(\.collections,model) } }
                .navigationSplitViewStyle(.balanced)
        } else { NavigationStack { list } }
    }
}
private struct ORGARenderSheet: View {
    let regular: Bool
    let model: CollectionsModel
    let card: RecapConversation
    let type: DynamicTypeSize
    var body: some View {
        if regular {
            ORGARenderColumns(regular:true,list:CollectionsView(model:model,open:{_ in},openBookmarks:{}),card:card,model:model)
                .sheet(isPresented:.constant(true)) {
                    ConversationCollectionsSheet(model:model,conversationID:card.conversationID!)
                        .environment(\.dynamicTypeSize,type)
                }
        } else { ConversationCollectionsSheet(model:model,conversationID:card.conversationID!) }
    }
}
