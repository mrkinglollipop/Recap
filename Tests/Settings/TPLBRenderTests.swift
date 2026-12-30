import XCTest
import SwiftUI
import UIKit
@testable import Recap

@MainActor final class TPLBRenderTests: XCTestCase {
    private func fixture() throws -> (RecapTemplatesModel,RecapTemplate) {
        let store = RecapTemplateStore(database:try RecapDatabase(path:":memory:"))
        let meetings = try store.create(name:"Meetings",outline:"Decisions · Follow-ups · People · Open questions")
        _ = try store.create(name:"Dictation",outline:"Ideas · Details · Questions")
        let rules = RecordingRuleStore(defaults:UserDefaults(suiteName:"tplb-render-"+UUID().uuidString)!)
        return (RecapTemplatesModel(store:store,rules:rules),meetings)
    }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
    }
    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    private func press(_ label: String,in view: UIView) async throws {
        let node = try XCTUnwrap(LiveAccessibility.elements(in:view.window ?? view).first { $0.isButton && $0.label == label },label)
        XCTAssertTrue(LiveAccessibility.activate(node), label) // toolbar icon buttons (#1095) are system bar buttons
        try await Task.sleep(for:.milliseconds(300))
    }
    func testPickerRendersFoldedUnfoldedLightDarkAndAX5AndSelection() async throws {
        let (model,meetings) = try fixture()
        let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TPLB-shots")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UIUserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (font,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                for (theme,scheme) in [("light",ColorScheme.light),("dark",.dark)] {
                    var selection = meetings.uid
                    let picker = RuleRecapTemplatePicker(selected:Binding(get:{selection},set:{selection=$0}),model:model,ruleTitle:"While a Review event is on")
                    let root: AnyView
                    if sizeClass == .regular {
                        root = AnyView(NavigationSplitView(columnVisibility:.constant(.all)) {
                            List { Text("While a Review event is on"); Text("Recap template: Meetings") }
                                .navigationTitle("Rules").navigationSplitViewColumnWidth(min:290,ideal:320,max:350)
                        } detail: { NavigationStack { picker } }.navigationSplitViewStyle(.balanced))
                    } else { root = AnyView(NavigationStack { picker }) }
                    try await LiveAccessibility.host(root.environment(\.horizontalSizeClass,sizeClass == .regular ? .regular : .compact).environment(\.dynamicTypeSize,type).preferredColorScheme(scheme),size:size,sizeClass:sizeClass) { view in
                        view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                        try await Task.sleep(for:.milliseconds(400))
                        let nodes = LiveAccessibility.elements(in:view.window ?? view)
                        XCTAssertTrue(nodes.contains { $0.label.contains("Recap Template") })
                        let format = UIGraphicsImageRendererFormat(); format.scale = 1
                        let image = UIGraphicsImageRenderer(size:size,format:format).image { _ in
                            _ = view.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true)
                        }
                        try XCTUnwrap(image.pngData()).write(to:folder.appendingPathComponent("picker-\(pose)-\(font)-\(theme).png"))
                        if !type.isAccessibilitySize {
                            XCTAssertTrue(nodes.contains { $0.label.contains("Dictation") })
                            let selected = try XCTUnwrap(nodes.first { $0.label.contains("Meetings") && $0.isButton })
                            XCTAssertTrue(selected.traits.contains(.selected))
                            let useDefault = try XCTUnwrap(nodes.first { $0.label.contains("Use Conversation Default") && $0.isButton })
                            XCTAssertTrue(useDefault.object.accessibilityActivate())
                            XCTAssertEqual(selection,"")
                            XCTAssertTrue(selected.object.accessibilityActivate())
                            XCTAssertEqual(selection,meetings.uid)
                        }
                        else {
                            // AX5 must retain access to named choices through the stock scrolling list.
                            for _ in 0..<20 {
                                if LiveAccessibility.elements(in:view).contains(where:{ $0.isButton && $0.label.hasPrefix("Meetings") }) { break }
                                for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                                    let bottom = max(0,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
                                    scroll.setContentOffset(CGPoint(x:0,y:min(bottom,scroll.contentOffset.y+scroll.bounds.height*0.6)),animated:false)
                                }
                                try await Task.sleep(for:.milliseconds(150))
                            }
                            let choice = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.isButton && $0.label.hasPrefix("Meetings") })
                            XCTAssertTrue(choice.object.accessibilityActivate())
                            XCTAssertEqual(selection,meetings.uid)
                        }
                    }
                }
            }
        }
    }
    func testNamedEditorSaveRenameCancelAndNameLimit() async throws {
        let (model,meetings) = try fixture()
        let size = CGSize(width:466,height:1000)
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template:meetings,model:model,draft:"People",nameDraft:"Reviews") },size:size) { view in
            try await press("Save",in:view)
        }
        XCTAssertEqual(try model.store?.all().first { $0.uid == meetings.uid }?.name,"Reviews")
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template:meetings,model:model,nameDraft:String(repeating:"n",count:41)) },size:size) { view in
            try await press("Save",in:view)
            XCTAssertTrue(LiveAccessibility.elements(in:view.window ?? view).contains { $0.label.contains("Keep the name to 40 characters.") })
        }
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template:meetings,model:model,draft:"Ideas",nameDraft:"Cancelled") },size:size) { view in
            try await press("Cancel",in:view)
        }
        XCTAssertEqual(try model.store?.all().first { $0.uid == meetings.uid }?.outline,"People")
        let blank = RecapTemplate(uid:"",name:"",outline:"",role:nil)
        try await LiveAccessibility.host(NavigationStack { TemplateEditorScreen(template:blank,model:model,draft:"Questions",isNew:true,nameDraft:"New notes") },size:size) { view in
            try await press("Save",in:view)
        }
        XCTAssertTrue(model.templates.contains { $0.name == "New notes" && $0.outline == "Questions" })
    }
    func testNamedEditorSupportsKeyboardWithSaveAtAX5() async throws {
        let (model,meetings) = try fixture()
        try await LiveAccessibility.host(NavigationStack {
            TemplateEditorScreen(template:meetings,model:model).environment(\.dynamicTypeSize,.accessibility5)
        },size:CGSize(width:466,height:678)) { view in
            let field = try XCTUnwrap(descendants(view).compactMap { $0 as? UITextField }.first)
            XCTAssertTrue(field.becomeFirstResponder())
            try await Task.sleep(for:.milliseconds(300))
            XCTAssertTrue(field.isFirstResponder)
            try await press("Save",in:view)
        }
        XCTAssertEqual(model.templates.first { $0.uid == meetings.uid },meetings)
    }

}
