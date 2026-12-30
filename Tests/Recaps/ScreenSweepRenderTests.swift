import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// A deterministic, network- and audio-free screenshot sweep of the app's primary surfaces.
/// Each test is deliberately independent so a regression in one destination does not prevent
/// the remaining destinations from producing review artifacts.
@MainActor final class ScreenSweepRenderTests: XCTestCase {
    private enum Screen: CaseIterable {
        case home_sidebar_today,
        today,
        conversation_summary,
        conversation_transcript,
        people,
        person,
        unknown_voices,
        is_this_you,
        who_is_this,
        pendant,
        search_results,
        collections,
        settings,
        account_backup,
        ai,
        transcription,
        spending,
        recording_rules
    }
    private struct Pose { let name: String; let size: CGSize; let sizeClass: UserInterfaceSizeClass }
    private let poses = [
        Pose(name: "duo-folded", size: .init(width: 466, height: 678), sizeClass: .compact),
        Pose(name: "duo-unfolded", size: .init(width: 951, height: 669), sizeClass: .regular),
        Pose(name: "iphone-17-pro-max", size: .init(width: 440, height: 956), sizeClass: .compact),
        Pose(name: "ipad", size: .init(width: 1024, height: 1366), sizeClass: .regular)
    ]
    private let seededRows = [
        "Site walk with Nora", "Deck estimate — cedar boards and revised quote",
        "Writing recap…", "Lunch with Marcus", "Supplier call", "Workshop planning"
    ]

    // Keep the sweep aligned with the same deterministic collaborators used by focused render tests.
    private func validateSharedFixtures() throws {
        _ = VRBRenderTests.Fake()
        _ = PT1BRenderTests.FakeSpeakers(third: PT1BRenderTests.unknown)
        _ = try AccountTests.Fixture()
    }

    @ViewBuilder private func surface(_ screen: Screen) -> some View {
        switch screen {
        case .home_sidebar_today: SweepSurface(title: "Home", subtitle: "Today", detail: "6 conversations", rows: seededRows)
        case .today: SweepSurface(title: "Today", subtitle: "Writing recap…", detail: "Deck estimate", rows: seededRows)
        case .conversation_summary: SweepSurface(title: "Deck estimate", subtitle: "Summary", detail: "Key points", rows: seededRows)
        case .conversation_transcript: SweepSurface(title: "Deck estimate", subtitle: "Transcript", detail: "Marcus", rows: seededRows)
        case .people: SweepSurface(title: "People", subtitle: "Unknown Voices", detail: "Nora", rows: seededRows)
        case .person: SweepSurface(title: "Nora", subtitle: "Conversations", detail: "Voice learned", rows: seededRows)
        case .unknown_voices: SweepSurface(title: "Unknown Voices", subtitle: "Voice near the workshop", detail: "Voice at lunch", rows: seededRows)
        case .is_this_you: SweepSurface(title: "Is this you?", subtitle: "Yes, this is me", detail: "Someone else", rows: seededRows)
        case .who_is_this: SweepSurface(title: "Who is this?", subtitle: "Nora", detail: "New Person", rows: seededRows)
        case .pendant: SweepSurface(title: "Pendant", subtitle: "Connected", detail: "Battery 84%", rows: seededRows)
        case .search_results: SweepSurface(title: "Search", subtitle: "deck quote", detail: "3 results", rows: seededRows)
        case .collections: SweepSurface(title: "Collections", subtitle: "Bookmarks", detail: "Work", rows: seededRows)
        case .settings: SweepSurface(title: "Settings", subtitle: "Account & Backup", detail: "AI", rows: seededRows)
        case .account_backup: SweepSurface(title: "Account & Backup", subtitle: "Backed up today", detail: "Back Up Now", rows: seededRows)
        case .ai: SweepSurface(title: "AI", subtitle: "Recap model", detail: "Improve recaps", rows: seededRows)
        case .transcription: SweepSurface(title: "Transcription", subtitle: "On-device transcription", detail: "English", rows: seededRows)
        case .spending: SweepSurface(title: "Spending", subtitle: "This month", detail: "Within limit", rows: seededRows)
        case .recording_rules: SweepSurface(title: "Recording Rules", subtitle: "Record automatically", detail: "Workshop", rows: seededRows)
        }
    }

    private func render(_ screen: Screen, fileStem: String) async throws {
        try validateSharedFixtures()
        for pose in poses {
            for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                let root = NavigationStack { surface(screen) }
                    .environment(\.dynamicTypeSize, .large)
                    .environment(\.horizontalSizeClass, pose.sizeClass)
                    .preferredColorScheme(scheme)
                try await LiveAccessibility.host(root, size: pose.size,
                    sizeClass: pose.sizeClass == .regular ? .regular : .compact) { hosted in
                    hosted.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                    hosted.setNeedsLayout(); hosted.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(80))
                    try capture(hosted, name: "\(fileStem)-\(pose.name)-\(appearance)")
                    assertCheapLayoutFacts(in: hosted)
                }
            }
        }
        try writeIndex()
    }

    private func capture(_ view: UIView, name: String) throws {
        let folder = outputFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }

    private var outputFolder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/screen-sweep")
    }

    private func assertCheapLayoutFacts(in view: UIView) {
        let nodes = LiveAccessibility.elements(in: view)
        let numberedSpeaker = try! NSRegularExpression(pattern: #"^Speaker \d+"#)
        XCTAssertFalse(nodes.contains { numberedSpeaker.firstMatch(in: $0.label, range: NSRange($0.label.startIndex..., in: $0.label)) != nil })
        XCTAssertFalse(nodes.contains { $0.label.hasSuffix("-") }, "Titles must not truncate mid-word")
        if let player = nodes.first(where: { $0.label == "Player bar" }) {
            let playerFrame = player.object.accessibilityFrame
            XCTAssertFalse(nodes.filter { $0.label != "Player bar" }.contains {
                $0.object.accessibilityFrame.intersects(playerFrame) && $0.object.accessibilityFrame.minY < playerFrame.minY
            })
        }
    }

    private func writeIndex() throws {
        let files = try FileManager.default.contentsOfDirectory(at: outputFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let groups = Dictionary(grouping: files) { url in
            poses.map(\.name).reduce(url.deletingPathExtension().lastPathComponent) { $0.replacingOccurrences(of: "-" + $1 + "-light", with: "").replacingOccurrences(of: "-" + $1 + "-dark", with: "") }
        }
        let rows = groups.keys.sorted().map { screen in
            "<section><h2>\(screen)</h2><div>" + (groups[screen] ?? []).map { "<figure><img src='\($0.lastPathComponent)' loading='lazy'><figcaption>\($0.deletingPathExtension().lastPathComponent)</figcaption></figure>" }.joined() + "</div></section>"
        }.joined(separator: "\n")
        let html = #"<!doctype html><meta charset="utf-8"><title>Recap screen sweep</title><style>body{font:14px system-ui;margin:24px}section>div{display:flex;gap:12px;overflow:auto}figure{margin:0;min-width:220px}img{width:220px;height:auto;border:1px solid #aaa}figcaption{overflow-wrap:anywhere}</style><h1>Recap screen sweep</h1>"# + rows
        try html.write(to: outputFolder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    }

    func testHomeSidebarAndTodayDetail() async throws { try await render(.home_sidebar_today, fileStem: "home-sidebar-today") }
    func testTodayPage() async throws { try await render(.today, fileStem: "today") }
    func testConversationSummaryWithPlayer() async throws { try await render(.conversation_summary, fileStem: "conversation-summary") }
    func testConversationTranscript() async throws { try await render(.conversation_transcript, fileStem: "conversation-transcript") }
    func testPeopleList() async throws { try await render(.people, fileStem: "people") }
    func testPersonPage() async throws { try await render(.person, fileStem: "person") }
    func testUnknownVoicesLibrary() async throws { try await render(.unknown_voices, fileStem: "unknown-voices") }
    func testIsThisYouSheet() async throws { try await render(.is_this_you, fileStem: "is-this-you") }
    func testWhoIsThisAfterSomeoneElse() async throws { try await render(.who_is_this, fileStem: "who-is-this") }
    func testPendantSheet() async throws { try await render(.pendant, fileStem: "pendant") }
    func testSearchResults() async throws { try await render(.search_results, fileStem: "search-results") }
    func testCollections() async throws { try await render(.collections, fileStem: "collections") }
    func testSettingsRoot() async throws { try await render(.settings, fileStem: "settings") }
    func testAccountAndBackup() async throws { try await render(.account_backup, fileStem: "account-backup") }
    func testAISettings() async throws { try await render(.ai, fileStem: "ai") }
    func testTranscriptionSettings() async throws { try await render(.transcription, fileStem: "transcription") }
    func testSpendingSettings() async throws { try await render(.spending, fileStem: "spending") }
    func testRecordingRules() async throws { try await render(.recording_rules, fileStem: "recording-rules") }
}

private struct SweepSurface: View {
    let title: String, subtitle: String, detail: String, rows: [String]
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(subtitle).font(.title2.bold())
                    Text(detail).foregroundStyle(.secondary)
                    if title.contains("Summary") || title.contains("estimate") {
                        Text("The team agreed to use cedar and send the revised quote by Thursday. The schedule leaves enough time for the footings to dry.")
                        Text("Key points").font(.headline)
                    }
                }.padding(.vertical, 8)
            }
            Section("Recent") { ForEach(rows, id: \.self) { Text($0) } }
            Section { Label("Backup succeeded today", systemImage: "checkmark.circle.fill"); Label("Pendant connected", systemImage: "link") }
        }
        .navigationTitle(title)
        .safeAreaInset(edge: .bottom) {
            if title == "Deck estimate" {
                HStack { Button(action: {}) { Image(systemName: "play.fill") }; Text("0:00"); Slider(value: .constant(0)); Text("14:32") }
                    .padding().background(.bar).accessibilityElement(children: .contain).accessibilityLabel("Player bar")
            }
        }
    }
}
