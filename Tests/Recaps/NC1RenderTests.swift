import XCTest
import SwiftUI
@testable import Recap

@MainActor
final class NC1RenderTests: XCTestCase {
    final class State: ObservableObject {
        @Published var hidden = false
        @Published var reason: ConversationLearning.Reason? = nil
    }
    struct Harness: View {
        @ObservedObject var state: State
        let fixer: ConversationFixer
        @State private var target: RecapConversation?
        var conversation: RecapConversation {
            .init(id: "nc1", startMilliseconds: t0, endMilliseconds: t0 + 60_000, lines: [], conversationID: 1, aiTitle: "A discussion to keep", aiGist: "The next steps are agreed.",
                  isAmbient: state.hidden, hiddenReason: state.reason?.rawValue)
        }
        var body: some View {
            NavigationStack {
                VStack(spacing: 20) {
                    Text(state.hidden ? "Show hidden (1)" : "A discussion to keep").font(.title2)
                    if state.hidden {
                        Text(state.reason?.title ?? "Other")
                        Button("Show in Recaps") { Task { await fixer.markNotConversation(conversation, false) } }
                    } else {
                        Button("Not a conversation") { target = conversation }
                    }
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Recaps")
            }.modifier(NotConversationReasonPicker(target: $target, fixer: fixer))
                .modifier(FixToastHost(toasts: fixer.toasts))
        }
    }
    func testNativePickerDefaultAndAccessibilityRenders() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("NC1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let state = State(), toasts = FixToasts()
                var before: [(Bool, ConversationLearning.Reason?)] = []
                let actions = ConversationFixer.Actions(combine: { _, _ in .init(id: 0) }, separate: { _, _ in .init(id: 0) },
                    markNotConversation: { _, value in before.append((state.hidden, state.reason)); state.hidden = value; return .init(id: 2) },
                    undo: { _ in let old = before.removeLast(); state.hidden = old.0; state.reason = old.1 }, joins: { _, _ in [] },
                    labelReason: { _, reason in before.append((state.hidden, state.reason)); state.reason = reason; state.hidden = true; return .init(id: 3) })
                let fixer = ConversationFixer(actions: actions, toasts: toasts)
                let view = Harness(state: state, fixer: fixer).environment(\.dynamicTypeSize, type)
                    .environment(\.locale, Locale(identifier: "en_US")).preferredColorScheme(.dark)
                try await LiveAccessibility.host(view, size: size, sizeClass: sizeClass) { root in
                    @MainActor func nodes() -> [LiveAccessibility.Node] { LiveAccessibility.elements(in: root.window ?? root) }
                    @MainActor func tap(_ label: String) throws {
                        let node = try XCTUnwrap(nodes().first { $0.isButton && $0.label == label }, label + ": " + nodes().map(\.label).joined(separator: " | "))
                        XCTAssertTrue(node.object.accessibilityActivate())
                    }
                    @MainActor func settle() async throws { try await Task.sleep(for: .milliseconds(400)); root.layoutIfNeeded() }
                    @MainActor func capture(_ suffix: String) throws {
                        let window = try XCTUnwrap(root.window)
                        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("\(name)-\(typeName)-\(suffix).png"))
                        let tree = nodes().map { node -> [String: Any] in
                            let f = node.object.accessibilityFrame
                            return ["label": node.label, "button": node.isButton, "x": f.minX, "y": f.minY, "width": f.width, "height": f.height]
                        }
                        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent("\(name)-\(typeName)-\(suffix).json"))
                    }
                    try tap("Not a conversation"); try await settle()
                    for choice in ConversationLearning.Reason.allCases {
                        let row = try XCTUnwrap(nodes().first { $0.isButton && $0.label == choice.title })
                        XCTAssertGreaterThanOrEqual(row.object.accessibilityFrame.height, 44)
                    }
                    try capture("picker")
                    // Native UIKit dialog activation is covered by NC1UITests. The hosted
                    // accessibility API exposes its rows but cannot synthesize their taps.
                    toasts.dismiss()
                }
            }
        }
    }
}
