import XCTest
import SwiftUI
import UIKit
import GRDB
@testable import Recap

final class CNT12RenderTests: XCTestCase {
    private func clock(_ hour: Int, _ minute: Int) -> Int64 {
        let cal = Calendar.current
        return Int64(cal.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: hour, minute: minute))!.timeIntervalSince1970 * 1000)
    }
    private func card(stopped: Bool) -> RecapConversation {
        let lo = stopped ? clock(10,20) : clock(12,40)
        let draft = stopped ? clock(10,50) : clock(13,5)
        let title = stopped ? "Lumber for the raised beds" : "Club science unit and Thursday’s lab"
        let gist = stopped ? "Untreated pine for two raised beds comes to about $140; Luis cuts it to length, delivery is Saturday, and the soil order waits until Sunday." : "The lab moves to Thursday at 1 PM; two parents still need to confirm; you offered to bring the trays."
        let line = TranscriptChunk(id: stopped ? 12 : 11,segmentID: stopped ? 2 : 1,start: Double(lo)/1000,end: Double(lo+60_000)/1000,text: gist,audioPath: "")
        return RecapConversation(id: stopped ? "stopped" : "retrying",startMilliseconds: lo,endMilliseconds: lo + (stopped ? 46 : 58)*60_000,lines: [line],conversationID: stopped ? 42 : 41,aiTitle: title,aiGist: gist,
            draftSpans: [.init(segmentID: line.segmentID,startMilliseconds: draft,endMilliseconds: draft+600_000,stopped: stopped,
                failureDetails: ["Cloud (x-ai/grok-stt-2.0): SQLite 1/1: no such table: main.transcript_fts_old in: INSERT INTO transcript_chunk(text,engine)"])])
    }
    @MainActor func testApprovedDraftStatesAtBothDuoPosesTextSizesAndThemes() async throws {
        LiveAccessibility.enable()
        let fixture = try SearchFixture()
        let values = [card(stopped: false),card(stopped: true)]
        for value in values {
            _ = try fixture.chunk(value.lines[0].text,value.startMilliseconds,value.startMilliseconds+60_000,segment:value.lines[0].segmentID,announce:false)
            try await fixture.database.queue.write { db in
                try db.execute(sql:"INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2026-11-14','closed')",arguments:[value.conversationID!,value.startMilliseconds,value.endMilliseconds])
            }
            let section = value.id == "stopped" ? "Untreated pine, not cedar." : "The lab moves to Thursday at 1 PM."
            let body: [String:Any] = ["title":value.title,"gist":value.aiGist!,"summary_sections":[["heading":"Decisions","body":section]]]
            try fixture.summary(value.conversationID!,body:String(decoding:try JSONSerialization.data(withJSONObject:body),as:UTF8.self))
        }
        let coordinator = AskCoordinator(database:fixture.database,service:nil,choices:AskModelSettings(defaults:try AccountSettings(database:fixture.database),keys:FakeKeys()))
        for (pose,size,width) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (text,type) in [("default",DynamicTypeSize.large),("ax5",.accessibility5)] {
                for (theme,scheme) in [("light",ColorScheme.light),("dark",.dark)] {
                    let suffix = "\(pose)--\(text)-\(theme)"
                    let home = RecapsList(conversations: values,updatedAt:nil,playback:nil,sample:true)
                    try await capture(home,name:"home-\(suffix)",size:size,width:width,type:type,scheme:scheme)
                    for value in values {
                        let page = RecapView(conversation:value,playback:nil).environment(\.askCoordinator,coordinator).environment(\.askScreenHandoff,true)
                        if pose == "unfolded" {
                            let split = HStack(spacing:0) {
                                RecapsList(conversations:values,updatedAt:nil,playback:nil,sample:true).frame(width:360).environment(\.horizontalSizeClass,.compact)
                                Divider()
                                page
                            }
                            try await capture(split,name:"page-\(value.id)-\(suffix)",size:size,width:width,type:type,scheme:scheme)
                        } else {
                            try await capture(page,name:"page-\(value.id)-\(suffix)",size:size,width:width,type:type,scheme:scheme)
                        }
                    }
                }
            }
        }
    }
    @MainActor private func capture<V:View>(_ view: V,name:String,size:CGSize,width:UserInterfaceSizeClass,type:DynamicTypeSize,scheme:ColorScheme) async throws {
        let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CNT12-shots")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let content = view.environment(\.dynamicTypeSize,type).environment(\.horizontalSizeClass,width).environment(\.locale,Locale(identifier:"en_US")).environment(\.colorScheme,scheme).preferredColorScheme(scheme)
        let root = content.frame(width:size.width,height:size.height)
        let controller = UIHostingController(rootView:root); controller.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene:scene); window.frame = CGRect(origin:.zero,size:size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.traitOverrides.horizontalSizeClass = width == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        container.addChild(controller); container.view.addSubview(controller.view); controller.didMove(toParent:container)
        controller.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        controller.view.frame = CGRect(origin:.zero,size:size); controller.view.layoutIfNeeded()
        do {
            let host = controller.view!
            try await Task.sleep(for:.milliseconds(350))
            func save(_ suffix:String) throws {
                let image = UIGraphicsImageRenderer(size:size).image { _ in _ = host.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true) }
                try XCTUnwrap(image.pngData()).write(to:folder.appendingPathComponent(name+suffix+".png"))
            }
            controller.view.frame = CGRect(origin:.zero,size:size); controller.view.layoutIfNeeded()
            try save("")
            var labels = LiveAccessibility.elements(in:host).map(\.label)
            func scrolls(_ view:UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
            for (n,scroll) in scrolls(host).enumerated() where scroll.contentSize.height > scroll.bounds.height + 20 {
                scroll.setContentOffset(CGPoint(x:0,y:min(scroll.contentSize.height-scroll.bounds.height,scroll.bounds.height*0.7)),animated:false)
                try await Task.sleep(for:.milliseconds(100)); host.layoutIfNeeded()
                labels += LiveAccessibility.elements(in:host).map(\.label)
                try save("-scroll\(n)")
            }
            let nodes = LiveAccessibility.elements(in:host)
            if let why = nodes.first(where: { $0.label.hasSuffix("Why?") }) {
                XCTAssertTrue(why.object.accessibilityActivate())
                try await Task.sleep(for:.milliseconds(100))
                let expanded = LiveAccessibility.elements(in:host)
                XCTAssertTrue(expanded.contains { $0.label.contains("SQLite 1/1") })
                try save("-details")
            }
            if name.hasPrefix("page-stopped"), type == .large {
                XCTAssertEqual(nodes.filter { $0.label == "Retry transcription" }.count,1)
                XCTAssertFalse(labels.contains { $0.contains("Couldn't finish. Tap to retry") || $0 == "No speech found" || $0 == "100%" })
            }
            try labels.joined(separator:"\n").write(to:folder.appendingPathComponent(name+".txt"),atomically:true,encoding:.utf8)
        }
    }
}
