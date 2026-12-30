import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// PAUSE1: the Pendant sheet while recording (`p-sheet.png`), on the Until… picker (`p-until.png`) and while paused
/// (`p-paused.png`), on the folded Duo. Each tap is checked by the request it sends. PNGs are kept as attachments.
@MainActor final class PAUSE1RenderTests: XCTestCase {
    private static let folded = CGSize(width: 466, height: 678)
    /// Tall enough to reach every row without scrolling, for the taps; the folded render is the evidence.
    private static let tall = CGSize(width: 466, height: 1_300)

    private final class Requests { var sent: [PendantPauseRequest] = []; var resumed = 0 }

    /// 2:45 PM local today, as in the mocks.
    private static func today(_ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
    }
    private static func model(paused: Bool) -> PendantStatusModel {
        let now = CaptureSession.milliseconds(today(14, 45))
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: now - 1_000,
                                       storageStatus: "Up to date", warning: nil, pause: .recording,
                                       pauseLength: .oneHour, pauseOutcome: nil, now: now)
        if paused { model.pause = .pausedUntil(CaptureSession.milliseconds(today(17, 0))) }
        return model
    }
    private func sheet(_ model: PendantStatusModel, _ requests: Requests, picker: Bool = false) -> some View {
        NavigationStack {
            PendantStatus(model: model, request: { requests.sent.append($0) }, resume: { requests.resumed += 1 }, startOnPicker: picker)
                .navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline)
        }.environment(\.locale, Locale(identifier: "en_US")).environment(\.pendantIconMotionDisabled, true)
    }
    private static func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
    private func nodes(_ view: UIView) -> [LiveAccessibility.Node] { LiveAccessibility.elements(in: view) }
    private func button(_ label: String, in view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(nodes(view).first { $0.isButton && Self.plain($0.label).hasPrefix(label) }, "\(label): \(nodes(view).map(\.description))")
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    func testSheetWhileRecording() async throws {
        let requests = Requests()
        try await LiveAccessibility.host(sheet(Self.model(paused: false), requests), size: Self.folded) { view in
            try attach(view, name: "p-sheet")
            let labels = nodes(view).map { Self.plain($0.label) }
            XCTAssertFalse(labels.contains { $0.hasPrefix("Pause for") }, "the single Pause button is gone")
            XCTAssertTrue(labels.contains { $0.localizedCaseInsensitiveContains("Pause recording") }, labels.description)
            // The three lengths sit side by side, each with its end time.
            let lengths = try ["15 min", "1 hour", "4 hours"].map { try button($0, in: view) }
            XCTAssertTrue(Self.plain(lengths[0].label).contains("until 3:00"), lengths[0].description)
            XCTAssertTrue(Self.plain(lengths[2].label).contains("until 6:45"), lengths[2].description)
            XCTAssertEqual(lengths[0].object.accessibilityFrame.midY, lengths[2].object.accessibilityFrame.midY, accuracy: 2)
            XCTAssertLessThan(lengths[0].object.accessibilityFrame.minX, lengths[1].object.accessibilityFrame.minX)
            XCTAssertTrue(try button("1 hour", in: view).object.accessibilityActivate())
            XCTAssertEqual(requests.sent, [.length(.oneHour)], "one tap pauses")
        }
        try await LiveAccessibility.host(sheet(Self.model(paused: false), requests), size: Self.tall) { view in
            XCTAssertTrue(try button("Until I resume", in: view).object.accessibilityActivate())
            XCTAssertEqual(requests.sent.last, .length(.untilResume))
            let until = try button("Until…", in: view)
            XCTAssertLessThan(try button("4 hours", in: view).object.accessibilityFrame.maxY, until.object.accessibilityFrame.minY)
            XCTAssertTrue(until.object.accessibilityActivate()); try await settle()
            XCTAssertNotNil(try button("Pause Until", in: view), "Until… opens the picker in place")
        }
    }

    func testUntilPicker() async throws {
        let requests = Requests()
        try await LiveAccessibility.host(sheet(Self.model(paused: false), requests, picker: true), size: Self.tall) { view in
            // The mock's state: 5:00 PM chosen.
            XCTAssertTrue(try button("5:00 PM", in: view).object.accessibilityActivate()); try await settle()
            XCTAssertTrue(try button("5:00 PM", in: view).isSelected)
            for chip in ["3:00 PM", "Tonight, 9:00 PM", "Tomorrow, 8:00 AM"] { XCTAssertNotNil(try button(chip, in: view)) }
            XCTAssertTrue(nodes(view).contains { Self.plain($0.label) == "2 hours 15 minutes" }, nodes(view).map(\.description).description)
            let confirm = try button("Pause Until 5:00 PM", in: view)
            XCTAssertTrue(confirm.object.accessibilityActivate())
            XCTAssertEqual(requests.sent, [.until(Self.today(17, 0))])
        }
        try await LiveAccessibility.host(sheet(Self.model(paused: false), requests, picker: true), size: Self.folded) { view in
            XCTAssertTrue(try button("5:00 PM", in: view).object.accessibilityActivate()); try await settle()
            try attach(view, name: "p-until")
        }
        // Past midnight the button names the day.
        try await LiveAccessibility.host(sheet(Self.model(paused: false), requests, picker: true), size: Self.tall) { view in
            XCTAssertTrue(try button("Tomorrow, 8:00 AM", in: view).object.accessibilityActivate()); try await settle()
            XCTAssertNotNil(try button("Pause Until Tomorrow, 8:00 AM", in: view))
        }
    }

    func testSheetWhilePaused() async throws {
        let requests = Requests()
        try await LiveAccessibility.host(sheet(Self.model(paused: true), requests), size: Self.folded) { view in
            try attach(view, name: "p-paused")
            let labels = nodes(view).map { Self.plain($0.label) }
            XCTAssertTrue(labels.contains { $0.contains("Until 5:00 PM · 2 h 15 min left") }, labels.description)
            XCTAssertTrue(try button("Resume Now", in: view).object.accessibilityActivate())
            XCTAssertEqual(requests.resumed, 1)
        }
        try await LiveAccessibility.host(sheet(Self.model(paused: true), requests), size: Self.tall) { view in
            let change = try button("Change end time", in: view)
            XCTAssertTrue(Self.plain(change.label).contains("5:00 PM"), change.description)
            XCTAssertTrue(try button("Until I resume", in: view).object.accessibilityActivate())
            XCTAssertEqual(requests.sent, [.changeEnd(nil)])
            XCTAssertTrue(change.object.accessibilityActivate()); try await settle()
            // The same picker, starting on the current end; confirming moves the end.
            XCTAssertTrue(try button("Pause Until 5:00 PM", in: view).object.accessibilityActivate())
            XCTAssertEqual(requests.sent.last, .changeEnd(Self.today(17, 0)))
        }
        // Paused until resumed: no Until I resume row (nothing to drop).
        var open = Self.model(paused: true); open.pause = .pausedUntilResumed
        try await LiveAccessibility.host(sheet(open, requests), size: Self.tall) { view in
            XCTAssertNotNil(try button("Change end time", in: view))
            XCTAssertFalse(nodes(view).contains { $0.isButton && $0.label == "Until I resume" })
        }
    }

    private func attach(_ view: UIView, name: String) throws {
        view.layoutIfNeeded()
        var drawn = false
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            drawn = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        let attachment = XCTAttachment(image: image)
        attachment.name = "pause1-\(name)"; attachment.lifetime = .keepAlways
        add(attachment)
        let tree = XCTAttachment(string: nodes(view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n"))
        tree.name = "pause1-\(name)-tree"; tree.lifetime = .keepAlways
        add(tree)
    }
}
