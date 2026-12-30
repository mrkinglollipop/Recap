import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// TPL2: the recap's visible Write with Template control, and the sheet's three states from the
/// mock (Writing, Result, Error), on the iPhone Duo folded and unfolded, at default type and AX5.
/// Shots go to build/tpl2-shots/.
@MainActor final class TPL2RenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private let types: [(String, DynamicTypeSize)] = [("default", .large), ("ax5", .accessibility5)]

    private static func write(_ database: RecapDatabase, _ body: (Database) throws -> Void) throws { try database.queue.write(body) }
    private func capture(_ view: UIView, name: String) throws -> [String] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/tpl2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        return LiveAccessibility.elements(in: view).map(\.label)
    }

    private let template = RecapTemplate(uid: "tpl-meetings", name: "Meetings", outline: "Decisions · Who said they'd do what · Open questions", role: nil)
    private var record: TemplateResultRecord {
        let start: Int64 = 1_794_405_720_000
        return TemplateResultRecord(conversationID: 1, templateUID: template.uid, templateName: template.name, outline: template.outline, fingerprint: "f",
            body: TemplateResultBody(intro: "Priya and Mark agreed to print the spring catalog Friday and cut the index page.", sections: [
                .init(heading: "Decisions", points: [.init(text: "Print the spring catalog on Friday.", at: start + 252_000),
                                                     .init(text: "Drop the index page from this edition.", at: start + 700_000)]),
                .init(heading: "Who said they'd do what", points: [.init(text: "Priya will send the final copy by Wednesday.", at: start + 903_000),
                                                                   .init(text: "Mark will check the color proof at the printer.", at: start + 1_371_000)]),
                .init(heading: "Open questions", points: [.init(text: "Should the cover mention the summer sale?", at: start + 1_638_000)])]),
            model: ClaudeAPI.models[0], costMicroUSD: 70_000, createdAt: start + 31 * 60_000)
    }

    func testSheetStatesInBothDuoPosesAtDefaultAndAX5() async throws {
        let start: Int64 = 1_794_405_720_000
        let states: [(String, TemplateResultModel.Phase, [String])] = [
            ("writing", .writing(estimateMicroUSD: 70_000), ["Writing with Opus 5.5…", "Cancel"]),
            ("result", .result(record, templateEdited: false), ["Decisions", "Print the spring catalog on Friday.", "Done", "Copy", "Share"]),
            ("edited", .result(record, templateEdited: true), ["Template edited", "Update"]),
            ("error", .failed(.network), ["Couldn’t write this recap", "Claude didn’t respond. Check your connection and try again.", "Try Again"]),
            ("ondevice", .failed(.onDeviceOnly), ["Turn off On-device Only to use templates."])]
        for (pose, size, sizeClass) in poses {
            for (font, type) in types {
                for (name, phase, expected) in states {
                    let model = TemplateResultModel(service: nil, conversationID: 1, template: template, modelTitle: "Opus 5.5", phase: phase)
                    let sheet = TemplateResultSheet(model: model, subtitle: "Design sync · 31min", start: start) { _ in }
                        .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass)
                    try await LiveAccessibility.host(sheet, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                        try await Task.sleep(for: .milliseconds(400))
                        let labels = try capture(view, name: "sheet-\(name)-\(pose)-\(font)")
                        // Toolbar buttons (Cancel, Done) reach the hosted tree only in the folded pose.
                        for label in expected where pose == "folded" || !["Cancel", "Done"].contains(label) {
                            XCTAssertTrue(labels.contains { $0.contains(label) }, "\(name) \(pose) \(font): \(label) in \(labels)")
                        }
                        if name == "ondevice" { XCTAssertFalse(labels.contains("Try Again"), "no retry when retrying can't help") }
                    }
                }
            }
        }
    }

    func testRecapShowsWriteWithTemplateInBothDuoPoses() async throws {
        let f = try SearchFixture()
        for (index, text) in ["Let's ship onboarding Friday.", "I'll send the final copy by Wednesday."].enumerated() {
            try f.chunk(text, f.t(Double(index) * 6), f.t(Double(index) * 6 + 5), announce: false)
        }
        try Self.write(f.database) { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,?,?,'2026-05-28','closed')", arguments: [f.t(0), f.t(30)])
            try db.execute(sql: "INSERT INTO recap_template(uid,name,outline) VALUES('tpl-meetings','Meetings','Decisions · Follow-ups')")
        }
        try f.summary(41, body: #"{"title":"Design sync","gist":"Onboarding ships Friday."}"#)
        let card = try XCTUnwrap(TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false).recapConversations().first)
        XCTAssertEqual(card.conversationID, 41)
        for (pose, size, sizeClass) in poses {
            for (font, type) in types {
                let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(keys: FakeKeys()))
                let root = NavigationStack { RecapView(conversation: card, playback: nil) }
                    .environment(\.askCoordinator, coordinator).environment(\.dynamicTypeSize, type)
                    .environment(\.horizontalSizeClass, sizeClass)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    let labels = try capture(view, name: "recap-entry-\(pose)-\(font)")
                    XCTAssertTrue(labels.contains { $0.contains("Write with Template") }, "\(pose) \(font): \(labels)")
                }
            }
        }
    }

    func testExpandedAndDetailedVisualResultsInBothDuoPoses() async throws {
        let chart = #"{"type":"bar","series":[{"name":"Votes","points":[{"x":"A","y":3},{"x":"B","y":2}]}]}"#
        let tiers: [(String, [TemplateResultBody.Visual])] = [
            ("Expanded", [.init(kind: .chart, title: "Options", spec: chart, fallback: "Option A received three votes; B received two.")]),
            ("Detailed", [.init(kind: .diagram, title: "Decision flow", spec: "flowchart LR\nA[Discuss] --> B[Decide]", fallback: "The team discussed the options, then decided.")])]
        for (tier, visuals) in tiers {
            let template = RecapTemplate(uid: tier.lowercased(), name: tier, outline: "Key points", role: nil)
            let body = TemplateResultBody(intro: "The team weighed two options.", sections: [
                .init(heading: "Key points", points: [.init(text: "They chose option A.", at: 1_794_405_721_000)])], visuals: visuals)
            let record = TemplateResultRecord(conversationID: 1, templateUID: template.uid, templateName: tier, outline: template.outline,
                fingerprint: "visual", body: body, model: ClaudeAPI.models[0], costMicroUSD: 1, createdAt: 1_794_405_722_000)
            for (pose, size, sizeClass) in poses {
                for (font, type) in types {
                    let model = TemplateResultModel(service: nil, conversationID: 1, template: template, modelTitle: "Opus 5.5", phase: .result(record, templateEdited: false))
                    let sheet = TemplateResultSheet(model: model, subtitle: "Decision meeting", start: 1_794_405_720_000) { _ in }
                        .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass)
                    try await LiveAccessibility.host(sheet, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                        try await Task.sleep(for: .milliseconds(500))
                        let labels = try capture(view, name: "sheet-\(tier.lowercased())-visual-\(pose)-\(font)")
                        XCTAssertTrue(labels.contains { $0.contains(visuals[0].title) }, "\(tier) \(pose) \(font): \(labels)")
                    }
                }
            }
        }
    }
}
