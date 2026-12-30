import XCTest
import SwiftUI
@testable import Recap

/// Rendered UIKit windows with live AX traversal, using the pinned simulator's test host.
@MainActor final class BM1RenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width:466,height:678), .compact), ("unfolded", .init(width:951,height:669), .regular)]
    private let sizes: [(String, DynamicTypeSize)] = [("default",.large),("largest",.accessibility5)]
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("BM1-shots")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let image = UIGraphicsImageRenderer(size:view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in:view.bounds,afterScreenUpdates:true))
        }
        try XCTUnwrap(image.pngData()).write(to:folder.appendingPathComponent(name+".png"))
        let nodes = LiveAccessibility.elements(in:view)
        let text = nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") actions=\(($0.object.accessibilityCustomActions ?? []).map(\.name).joined(separator:"|")) frame=\($0.object.accessibilityFrame)" }.joined(separator:"\n")
        try text.write(to:folder.appendingPathComponent(name+"-tree.txt"),atomically:true,encoding:.utf8)
        let geometry: [[String:Any]] = nodes.map { node in
            let f = node.object.accessibilityFrame
            return ["AXLabel":node.label,"type":node.isButton ? "Button" : "StaticText", "frame":["x":f.minX,"y":f.minY,"width":f.width,"height":f.height]]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options:.prettyPrinted).write(to:folder.appendingPathComponent(name+"-ax.json"))
    }
    private func host<V: View>(_ root: V, size:CGSize, cls:UserInterfaceSizeClass, type:DynamicTypeSize, body:(UIView) async throws -> Void) async throws {
        try await LiveAccessibility.host(root.environment(\.horizontalSizeClass,cls).environment(\.dynamicTypeSize,type).preferredColorScheme(.dark),size:size,sizeClass:cls == .regular ? .regular : .compact) { view in
            try await Task.sleep(for:.milliseconds(600)); try await body(view)
        }
    }
    private func fixture() -> RecapConversation {
        let start = Int64(Date().timeIntervalSince1970*1000)-300_000
        let lines = [TranscriptChunk(id:1,segmentID:1,start:Double(start)/1000,end:Double(start+20_000)/1000,text:"Dan: I'll send the footing photos by Friday.",audioPath:"")]
        return RecapConversation(id:"bm1-card",startMilliseconds:start,endMilliseconds:start+60_000,lines:lines,conversationID:1,aiTitle:"Footing photos and the pour",aiGist:"Dan will send the photos by Friday.",bookmarked:true,markedOnPendant:true)
    }
    private func fixer() -> ConversationFixer {
        let f = ConversationFixer(actions:.init(combine:{_,_ in .init(id:1)},separate:{_,_ in .init(id:2)},markNotConversation:{_,_ in .init(id:3)},undo:{_ in},joins:{_,_ in []}),toasts:FixToasts())
        f.setBookmark = {_,_ in}
        return f
    }
    func testBookmarkListAndRecapAcrossSizes() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        // The app always gives Home and Files the folders model.
        let database = try RecapDatabase(path: ":memory:")
        let collections = CollectionsModel(database: database)
        for (pose,size,cls) in poses { for (font,type) in sizes {
            let card = fixture(), f = fixer(), name = "\(pose)-\(font)"
            // HOM3: Bookmarked opens its own list, not a filter on Home.
            let list = RecapsList(conversations:[card],updatedAt:nil,playback:nil,sample:false,needsPairing:false,fixer:f,hiddenCount:1)
            try await host(list.environment(\.collections, collections),size:size,cls:cls,type:type) { view in
                try capture(view,"list-"+name)
                let nodes = LiveAccessibility.elements(in:view)
                let row = try XCTUnwrap(nodes.first { $0.label.contains("Footing photos and the pour") && $0.isButton })
                XCTAssertTrue(row.label.contains("Marked on pendant"))
                XCTAssertTrue((row.object.accessibilityCustomActions ?? []).map(\.name).contains("Remove bookmark"))
                guard type == .large else { return }
                XCTAssertFalse(nodes.contains { $0.label == "Hidden" }, "HDR1: Hidden is in the ⋯ menu")
                XCTAssertFalse(nodes.contains { $0.label == "Bookmarked" && $0.isButton }, "Organize part 1: Bookmarked is in the Files tab")
            }
            // Organize part 1: Bookmarked is a 44 pt row in the Files tab, after Not in a Folder.
            let files = RecapsList(conversations:[card],updatedAt:nil,playback:nil,sample:false,needsPairing:false,fixer:f,hiddenCount:1,
                                   library: FilesLibraryEntry())
            if type == .large { try await host(files.environment(\.collections, collections),size:size,cls:cls,type:type) { view in
                let nodes = LiveAccessibility.elements(in:view)
                let tree = name + ": " + nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") \($0.object.accessibilityFrame)" }.joined(separator:" | ")
                let library = try XCTUnwrap(nodes.first { $0.label.hasPrefix("Bookmarked") && $0.isButton }, tree)
                XCTAssertGreaterThanOrEqual(library.object.accessibilityFrame.height, 43.5, tree)
                XCTAssertTrue(LiveAccessibility.activate(library), tree)
                try await Task.sleep(for:.milliseconds(650))
                try capture(view,"bookmarked-"+name)
                XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label.contains("Footing photos and the pour") && $0.isButton })
                XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label == "Bookmarked" && $0.isHeader }, "its own list")
            } }
            let recap = NavigationStack { RecapView(conversation:card,playback:nil,fixer:f) }
            try await host(recap,size:size,cls:cls,type:type) { view in
                try capture(view,"recap-"+name)
                let more = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label == "More" })
                XCTAssertTrue(more.isButton)
                let bookmark = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label == "Remove Bookmark" })
                XCTAssertTrue(bookmark.isButton)
                XCTAssertEqual(bookmark.object.accessibilityValue, "Marked on pendant")
                XCTAssertGreaterThanOrEqual(bookmark.object.accessibilityFrame.height, 43.999)
                let title = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == card.title && $0.isHeader })
                XCTAssertLessThan(bookmark.object.accessibilityFrame.minY, title.object.accessibilityFrame.minY)
                try capture(view,"bookmark-header-"+name)
            }
            let empty = RecapsList(conversations:[],updatedAt:nil,playback:nil,sample:false,needsPairing:false,initialPage:.bookmarked)
            try await host(empty,size:size,cls:cls,type:type) { view in
                try capture(view,"empty-"+name)
                XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label.contains("No bookmarked conversations") })
            }
        }}
    }
    func testBookmarkActionChangesOwnerStateAndReportsFailure() async throws {
        let f = fixer(); var saved: (Int64,Bool)?
        f.setBookmark = { saved = ($0,$1) }
        await f.bookmark(fixture())
        XCTAssertEqual(saved?.0,1); XCTAssertEqual(saved?.1,false)
        XCTAssertEqual(f.toasts.current?.title,"Bookmark removed")
        f.setBookmark = {_,_ in throw ConversationOperations.OperationError.missingConversation }
        await f.bookmark(fixture())
        XCTAssertEqual(f.toasts.current?.title,"Couldn’t update bookmark")
    }
}
