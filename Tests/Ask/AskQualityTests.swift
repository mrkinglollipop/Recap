import XCTest
import SwiftUI
import PDFKit
import GRDB
@testable import Recap

/// Recorded fake-model tool trace for the entire synthetic deck conversation below.
/// No paid provider call, owner data or real credentials are used.
enum AskQualityRecording {
    static let conversation = [
        "Mark: We need a deck plan, with cedar boards and five-foot stairs.",
        "Dan: Cedar boards cost $4,800, and the stairs cost $1,150.",
        "Mark: I prefer cedar to composite because we can repair individual boards.",
        "Dan: The footings need inspection before we order materials. I'll call the inspector Friday.",
        "Mark: Keep the oak tree and leave a path to the garden.",
        "Dan: We still need to choose the railing and confirm the permit fee.",
        "Mark: Let's seal in spring, after the boards dry."
    ]
    static let mindmap = """
    mindmap
      root((Deck plan))
        Materials
          Cedar boards
          Repairable boards
        Budget
          Boards $4800
          Stairs $1150
        Site
          Five-foot stairs
          Keep oak tree
          Garden access
        Before ordering
          Inspect footings
          Dan calls Friday
        Open questions
          Railing choice
          Permit fee
        Maintenance
          Seal in spring
          Let boards dry
    """
    static let flowchart = """
    flowchart TD
      A[Inspect footings] --> B{Inspection passed?}
      B -->|Yes| C[Order cedar boards]
      B -->|No| D[Repair footings]
      D --> A
      C --> E[Build deck and stairs]
      E --> F[Seal in spring]
    """
}

@MainActor final class AskQualityTests: XCTestCase {
    func testPromptRequiresCompleteSourceAndDiagramStructure() {
        let prompt = AskPrompt.instructions
        for rule in ["full transcript", "every next_page", "gist or search snippets", "mindmap", "flowchart", "sequenceDiagram", "real structure", "concise labels", "3 levels", "7 branches", "No placeholder", "invented facts"] {
            XCTAssertTrue(prompt.contains(rule), rule)
        }
    }

    func testRecordedMindmapReadsWholeConversationAndRendersBothThemesAndSizes() async throws {
        let f = try AskToolFixture()
        try f.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE segment_id=1")
            for (i, text) in AskQualityRecording.conversation.enumerated() {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')", arguments: [1793718900 + i * 10, 1793718905 + i * 10, text])
            }
        }
        let http = AskFakeHTTP([
            AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]),
            AskToolFixture.response(calls: [AskToolFixture.function("save_file", ["title": "Deck plan", "kind": "diagram", "content": AskQualityRecording.mindmap, "filename": "", "encoding": "text"])]),
            AskToolFixture.response(text: "Made a mind map from the full deck conversation. [s1]")
        ])
        let defaults = try AccountSettings(database: f.database)
        // R175 (SO-B): questions use Claude; tests of the OpenRouter Responses wire inject `.openrouter`.
        let service = AskService(database: f.database, asks: f.asks, http: http, keys: AskToolFixture.Keys(), defaults: defaults, provider: .openrouter)
        guard case .answered = await service.run(f.exchange, question: "Make a mind map of this conversation", scope: .conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000)) else { return XCTFail("Recorded model failed") }
        let requests = await http.all()
        let second = String(decoding: try XCTUnwrap(requests[1].httpBody), as: UTF8.self)
        for text in AskQualityRecording.conversation { XCTAssertTrue(second.contains(text), "Missing source line: \(text)") }
        // MRGM2 (ASKA8): save_file proposes a confirm card; the file exists only after the owner confirms.
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        try Self.confirmSaveFile(f)
        let file = try XCTUnwrap(f.asks.madeItems().first)
        XCTAssertEqual(file.spec, AskQualityRecording.mindmap)
        let renderer = MermaidRenderer()
        let files = f.made.files(renderers: .live(mermaid: renderer))
        let pdf = try await files.file(uid: file.uid, format: .pdf)
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        for label in ["Deck plan", "Permit fee", "Dan calls Friday", "Seal in spring"] {
            XCTAssertTrue(document.string?.contains(label) == true, "PDF lost \(label)")
        }
        let model = AskCoordinator(database: f.database, service: service, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()), madeFiles: files)
        for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let png = try await renderer.render(file.spec, format: .png, dark: scheme == .dark)
            let pixels = try XCTUnwrap(Pixels(png: png))
            XCTAssertGreaterThan(png.count, 1000)
            XCTAssertGreaterThan(min(pixels.width, pixels.height), 700)
            XCTAssertLessThanOrEqual(max(pixels.width, pixels.height), 4096)
            try png.write(to: Self.folder().appendingPathComponent("mindmap-\(mode)-export.png"))
            print("ASKQ1 mindmap \(mode): \(pixels.width)x\(pixels.height), scale \(renderer.lastPNGScale), redraw \(renderer.lastPNGRedrawn)")
            for (pose, size, sizeClass) in Self.poses {
                try await capture(AskDiagramPreview(file: file, model: model), name: "mindmap-\(pose)-\(mode)", size: size, sizeClass: sizeClass, scheme: scheme, wait: 0.2, waitForLabel: file.title)
            }
        }
        try Data(AskQualityRecording.conversation.joined(separator: "\n").utf8).write(to: Self.folder().appendingPathComponent("conversation.txt"))
        try Data(file.spec.utf8).write(to: Self.folder().appendingPathComponent("mindmap.mmd"))
        try Data(contentsOf: pdf).write(to: Self.folder().appendingPathComponent("mindmap.pdf"))
    }

    func testDiagramFitsBothDuoSizesAndKeepsZoomDuringLayout() {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 500), format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
        }
        let canvas = DiagramZoom.Canvas(frame: CGRect(x: 0, y: 0, width: 466, height: 600))
        let delegate = DiagramZoom.Coordinator()
        canvas.delegate = delegate
        canvas.picture.image = image
        canvas.setNeedsLayout(); canvas.layoutIfNeeded()
        XCTAssertEqual(canvas.minimumZoomScale, 0.466, accuracy: 0.001)
        canvas.zoomScale = 0.9
        canvas.setNeedsLayout(); canvas.layoutIfNeeded()
        XCTAssertEqual(canvas.zoomScale, 0.9, accuracy: 0.001, "A layout pass must not undo the person's zoom")
        canvas.frame.size = CGSize(width: 951, height: 600)
        canvas.setNeedsLayout(); canvas.layoutIfNeeded()
        XCTAssertEqual(canvas.minimumZoomScale, 0.951, accuracy: 0.001)
        XCTAssertEqual(canvas.zoomScale, 0.951, accuracy: 0.001)
        withExtendedLifetime(delegate) {}
    }

    func testFlowchartLightDarkAndNativeResolution() async throws {
        let renderer = MermaidRenderer()
        for dark in [false, true] {
            let png = try await renderer.render(AskQualityRecording.flowchart, format: .png, dark: dark)
            try png.write(to: Self.folder().appendingPathComponent("flowchart-\(dark ? "dark" : "light").png"))
            XCTAssertGreaterThan(png.count, 1000)
            XCTAssertEqual(renderer.lastPNGScale, 3)
            XCTAssertFalse(renderer.lastPNGRedrawn, "Native WebKit capture should supply real pixels, not an upscale")
        }
    }

    func testModelLabelsFromPersistedAttemptsForEveryProvider() async throws {
        for (provider, modelID, label) in [("openrouter", "x-ai/grok-4.7", "Grok 4.7"), ("xai", "grok-4.7", "Grok 4.7"), ("anthropic", "claude-opus-5-5", "Claude Opus 5.5"), ("openrouter", "vendor/custom-model", "vendor/custom-model")] {
            let f = try AskToolFixture()
            try f.write { db in
                _ = try f.asks.beginAttempt(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, provider: provider, model: modelID)
                try f.asks.finishExchange(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, answer: provider == "xai" ? "" : "Here is the deck plan.", sources: [], engine: "cloud")
                if provider == "xai" {
                    _ = try f.asks.addMadeItem(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, kind: .diagram, title: "Deck plan", spec: AskQualityRecording.mindmap, specVersion: 2, sources: [])
                }
            }
            let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
            XCTAssertEqual(exchange.modelLabel, label)
            let defaults = try AccountSettings(database: f.database)
            let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
            coordinator.select(try XCTUnwrap(f.asks.threads(limit: 10).first { $0.id == f.exchange.threadID }))
            let nodes = try await LiveAccessibility.host(AskSheet(model: coordinator), size: Self.poses[0].1, sizeClass: .compact) { LiveAccessibility.elements(in: $0) }
            XCTAssertTrue(nodes.contains { $0.label == label }, nodes.map(\.label).joined(separator: "\n"))
            try await capture(AskSheet(model: coordinator), name: "label-\(provider)-\(modelID.replacingOccurrences(of: "/", with: "-"))", size: Self.poses[0].1, sizeClass: .compact, scheme: .light, wait: 0.4)
        }
    }

    func testActualResponseModelOverridesRequestedModel() async throws {
        let f = try AskToolFixture()
        var object = try AskToolFixture.object(AskToolFixture.response(text: "Done"))
        object["model"] = "claude-sonnet-5-5"
        let http = AskFakeHTTP([try JSONSerialization.data(withJSONObject: object)])
        let defaults = try AccountSettings(database: f.database)
        // R175 (SO-B): questions use Claude; tests of the OpenRouter Responses wire inject `.openrouter`.
        let service = AskService(database: f.database, asks: f.asks, http: http, keys: AskToolFixture.Keys(), defaults: defaults, provider: .openrouter)
        guard case .answered = await service.run(f.exchange, question: "Hello", scope: .everything) else { return XCTFail() }
        XCTAssertEqual(try f.asks.exchanges(threadID: f.exchange.threadID).first?.modelLabel, "Claude Sonnet 5.5")
    }

    func testOnDeviceOnlyDiagramIsDisclosedWithoutNetwork() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP()
        let defaults = try AccountSettings(database: f.database)
        let service = AskService(database: f.database, asks: f.asks, http: http, keys: AskToolFixture.Keys(), defaults: defaults, device: DiagramDevice(answer: "Made a mind map."), isOnDeviceOnly: { true }, isOffline: { true })
        guard case .answered = await service.run(f.exchange, question: "Make a mind map", scope: .everything) else { return XCTFail() }
        let exchange = try XCTUnwrap(f.asks.exchanges(threadID: f.exchange.threadID).first)
        XCTAssertEqual(exchange.modelLabel, "On this iPhone")
        XCTAssertEqual(exchange.answer, AskService.deviceDisclosure + "\n\nMade a mind map.")
        // MRGM2 (ASKA8): the on-device answer proposes the file; confirming it makes exactly one.
        XCTAssertEqual(try f.asks.madeItems().count, 0)
        try Self.confirmSaveFile(f)
        XCTAssertEqual(try f.asks.madeItems().count, 1)
        let count = await http.count(); XCTAssertEqual(count, 0)
        let coordinator = AskCoordinator(database: f.database, service: service, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
        coordinator.select(try XCTUnwrap(f.asks.threads(limit: 10).first { $0.id == f.exchange.threadID }))
        try await capture(AskSheet(model: coordinator), name: "on-device-only", size: Self.poses[0].1, sizeClass: .compact, scheme: .light, wait: 0.5)
    }

    func testOfflineCloudDiagramDoesNotRunOnDevice() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP()
        let defaults = try AccountSettings(database: f.database)
        let service = AskService(database: f.database, asks: f.asks, http: http, keys: AskToolFixture.Keys(), defaults: defaults, device: DiagramDevice(answer: "Must not run"), isOnDeviceOnly: { false }, isOffline: { true })
        guard case .failed = await service.run(f.exchange, question: "Make a mind map", scope: .everything) else { return XCTFail("Offline Cloud Ask must stay on its Cloud path") }
        XCTAssertTrue(try f.asks.madeItems().isEmpty)
        let count = await http.count(); XCTAssertGreaterThan(count, 0, "Cloud selection still attempts only its Cloud path")
    }
    /// The owner's Create file tap on the one proposed save_file card.
    static func confirmSaveFile(_ f: AskToolFixture) throws {
        let uids = try f.database.queue.read { try String.fetchAll($0, sql: "SELECT uid FROM ask_action WHERE kind='save_file' AND state='proposed'") }
        XCTAssertEqual(uids.count, 1)
        try AskLocalActions(database: f.database).apply(uid: try XCTUnwrap(uids.first))
    }
    struct DiagramDevice: AskDeviceEngine {
        let answer: String
        func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
            _ = try await call(.init(callID: "diagram", name: "save_file", arguments: AskTools.json(["title": "Deck", "kind": "diagram", "content": AskQualityRecording.mindmap, "filename": "", "encoding": "text"])))
            return answer
        }
    }
    static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    static func folder() throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ASKQ1-shots")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func capture<V: View>(_ view: V, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass, scheme: ColorScheme, wait: Double, waitForLabel: String? = nil) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .compact ? .compact : .regular
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        try await Task.sleep(for: .seconds(wait))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        if let waitForLabel {
            for _ in 0..<400 {
                if LiveAccessibility.elements(in: host.view).contains(where: { $0.label == waitForLabel }) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertTrue(LiveAccessibility.elements(in: host.view).contains { $0.label == waitForLabel }, "Diagram did not finish drawing")
        }
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        let geometry: [[String: Any]] = nodes.map { node in
            let rect = node.object.accessibilityFrame
            return ["label": node.label, "type": node.isButton ? "Button" : "StaticText",
                    "frame": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: [.prettyPrinted, .sortedKeys]).write(to: Self.folder().appendingPathComponent(name + "-geometry.json"))
        let format = UIGraphicsImageRendererFormat(); format.scale = 2
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: Self.folder().appendingPathComponent(name + ".png"))
        try nodes.map(\.description).joined(separator: "\n").write(to: Self.folder().appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
