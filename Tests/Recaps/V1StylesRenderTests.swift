import XCTest
import SwiftUI
@testable import Recap

final class V1StylesRenderTests: XCTestCase {
    func testSpeakerColoursStayWithThePerson() {
        let cycle: [Color] = [.orange, .green, .purple, .pink, .teal, .indigo, .brown]
        for (index, color) in cycle.enumerated() {
            XCTAssertEqual(speakerColor(personID: Int64(index + 1)), color)
            XCTAssertEqual(speakerColor(personID: Int64(index + 8)), color)
        }
        XCTAssertEqual(speakerColor(personID: 21, isMe: true), .blue)
        XCTAssertEqual(speakerColor(personID: nil), .gray)
        let people: [Int64] = [3, 1, 8, 2]
        let before = Dictionary(uniqueKeysWithValues: people.map { ($0, speakerColor(personID: $0)) })
        for id in people.reversed() { XCTAssertEqual(before[id], speakerColor(personID: id)) }
    }

    @MainActor func testEveryPartAtThreeSizesDefaultAndAX5LightAndDark() async throws {
        let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
            ("folded", CGSize(width: 466, height: 678), .compact),
            ("unfolded", CGSize(width: 951, height: 669), .regular),
            ("17-pro-max", CGSize(width: 440, height: 956), .compact)
        ]
        for (pose, size, widthClass) in poses {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    for part in Part.allCases {
                        try await capture(part, name: "\(part.rawValue)-\(pose)-\(text)-\(appearance)",
                                          size: size, widthClass: widthClass, type: type, scheme: scheme)
                    }
                }
            }
        }
    }

    @MainActor func testControlsActivateAndMeetMinimumTargetsAtAX5() async throws {
        var played = 0, paused = 0, cancelled = 0, selected = 0, moments = 0, opened = 0
        let content = VStack(alignment: .leading, spacing: RecapSpacing.small) {
            HStack {
                ClipPlayButton { played += 1 }
                ClipPlayButton(isPlaying: true) { paused += 1 }
            }
            Button { selected += 1 } label: { Chip("Alex", systemImage: "person", isSelected: true) }
            Button { moments += 1 } label: { TimeChip("2:14") }
            Button { opened += 1 } label: {
                RecapCard(meta: "9:41", title: "Coffee", gist: "We made plans.")
            }
            LongTaskRow(title: "Preparing Audio", progress: 6, total: 14,
                        detail: "Joining clips.", timeRemaining: "8 min left") { cancelled += 1 }
        }
        .buttonStyle(.plain).padding(RecapSpacing.large)
        .environment(\.dynamicTypeSize, .accessibility5)
        try await LiveAccessibility.host(content, size: CGSize(width: 466, height: 1300)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            for label in ["Play Clip", "Pause Clip", "Alex", "Play at 2:14", "Coffee", "Cancel"] {
                let node = try XCTUnwrap(nodes.first { $0.isButton && $0.label.contains(label) }, "\(label): \(nodes)")
                // Accessibility coordinates can differ from layout by a fraction of a point.
                XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.width, 43.5, label)
                XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height, 43.5, label)
                XCTAssertTrue(node.object.accessibilityActivate(), label)
            }
            XCTAssertEqual([played, paused, cancelled, selected, moments, opened], [1, 1, 1, 1, 1, 1])
        }
    }

    private enum Part: String, CaseIterable {
        case card, groupedCard = "grouped-card", chips, time = "time-chip", clip = "clip-play", task = "long-task", speakers

        var title: String {
            switch self {
            case .card: "Conversation Card"
            case .groupedCard: "Grouped Card"
            case .chips: "Chips"
            case .time: "Time Chip"
            case .clip: "Clip Playback"
            case .task: "Long Task"
            case .speakers: "Speaker Colors"
            }
        }

        var required: [String] {
            switch self {
            case .card, .groupedCard: ["Coffee With Alex", "9:41", "Bookmarked"]
            case .chips: ["Alex", "Weekend", "Bookmarked"]
            case .time: ["Play at 2:14"]
            case .clip: ["Play Clip", "Pause Clip"]
            case .task: ["Preparing Audio", "Joining clips", "8 min left", "Cancel"]
            case .speakers: ["Me", "Orange", "Green", "Purple", "Pink", "Teal", "Indigo", "Brown", "Unknown"]
            }
        }
    }

    @MainActor @ViewBuilder private func component(_ part: Part) -> some View {
        switch part {
        case .card, .groupedCard:
            RecapCard(meta: "9:41 · 18 min · Home", title: "Coffee With Alex",
                      gist: "We picked a trail for Saturday and agreed to meet after breakfast.",
                      isBookmarked: true, surface: part == .groupedCard ? .grouped : .plain)
        case .chips:
            VStack(alignment: .leading, spacing: RecapSpacing.small) {
                Button {} label: { Chip("Alex", speakerColor: speakerColor(personID: 1)) }
                Button {} label: { Chip("Weekend", systemImage: "folder") }
                Button {} label: { Chip("Bookmarked", systemImage: "bookmark.fill", isSelected: true) }
            }.buttonStyle(.plain)
        case .time:
            Button {} label: { TimeChip("2:14") }.buttonStyle(.plain)
        case .clip:
            HStack(spacing: RecapSpacing.large) {
                ClipPlayButton {}
                ClipPlayButton(isPlaying: true) {}
            }
        case .task:
            LongTaskRow(title: "Preparing Audio", progress: 6, total: 14,
                        detail: "Joining clips · 6 of 14 min", timeRemaining: "About 8 min left", cancel: {})
        case .speakers:
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: RecapSpacing.medium) {
                ForEach(Array(["Me", "Orange", "Green", "Purple", "Pink", "Teal", "Indigo", "Brown", "Unknown"].enumerated()), id: \.offset) { index, name in
                    let color = speakerColor(personID: index == 8 ? nil : Int64(index), isMe: index == 0)
                    HStack(spacing: RecapSpacing.small) {
                        Circle().fill(color).frame(width: RecapStyle.speakerDot, height: RecapStyle.speakerDot)
                        Text(name).font(.footnote)
                    }
                    .padding(RecapSpacing.small)
                    .background(color.opacity(RecapStyle.avatarOpacity), in: .capsule)
                }
            }
        }
    }

    @MainActor private func capture(_ part: Part, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                    type: DynamicTypeSize, scheme: ColorScheme) async throws {
        LiveAccessibility.enable()
        let root = VStack(alignment: .leading, spacing: RecapSpacing.section) {
            Text(part.title).font(.headline)
            component(part)
            Spacer(minLength: 0)
        }
        .padding(RecapSpacing.large)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color(uiColor: part == .groupedCard ? .systemGroupedBackground : .systemBackground))
        .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, widthClass)
        .environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        let container = UIViewController()
        window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        for word in part.required {
            XCTAssertTrue(nodes.contains { $0.label.contains(word) }, "\(name) missing \(word): \(nodes)")
        }
        for node in nodes {
            let rect = node.object.accessibilityFrame
            guard !rect.isEmpty else { continue }
            XCTAssertGreaterThanOrEqual(rect.minX, -1, "\(name): \(node)")
            XCTAssertLessThanOrEqual(rect.maxX, size.width + 1, "\(name): \(node)")
            XCTAssertLessThanOrEqual(rect.maxY, size.height + 1, "\(name): \(node)")
        }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tree = nodes.map { node -> [String: Any] in
            let rect = node.object.accessibilityFrame
            return ["label": node.label, "button": node.isButton, "selected": node.isSelected,
                    "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appendingPathComponent(name + ".json"))
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
}
