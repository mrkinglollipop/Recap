import XCTest
import SwiftUI
import UIKit
@testable import Recap

@MainActor final class ImportFirstRunTests: XCTestCase {
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Import did not reach the expected state")
    }

    /// The closing sheet keeps showing what it showed; failure copy appears only for a real failure.
    func testClosingKeepsTheLastScreenAndOnlyFailureShowsFailure() async throws {
        for state in ["check-found", "added", "delete", "failed", "getting"] {
            let model = ImportsModel.fixture(state)
            let shown = model.screen
            XCTAssertNotNil(shown)
            model.close()
            XCTAssertNil(model.screen)
            XCTAssertEqual(model.shownScreen, shown)
        }
        let deleteFailed = ImportsModel.fixture("delete"); deleteFailed.screen = .deleteFailed
        deleteFailed.close()
        XCTAssertNil(deleteFailed.screen); XCTAssertEqual(deleteFailed.shownScreen, .deleteFailed)
        let cancelling = ImportsModel.fixture("check-found")
        cancelling.cancel()
        XCTAssertNil(cancelling.screen); XCTAssertEqual(cancelling.shownScreen, .check)

        // Cancelling Delete and a successful Delete both keep the Delete screen until the sheet is gone.
        let f = try ImportFixture(), row = try f.add()
        let model = ImportsModel(placement: f.placement); model.ready = true
        model.askDelete(row); XCTAssertEqual(model.shownScreen, .delete)
        model.cancel(); XCTAssertNil(model.screen); XCTAssertEqual(model.shownScreen, .delete)
        model.askDelete(row); model.delete()
        try await waitFor { model.screen == nil && model.ready }
        XCTAssertEqual(model.shownScreen, .delete)
    }

    /// The view itself keeps showing Added while the sheet slides away, rather than flashing the failure copy.
    func testClosingSheetStillShowsAddedAndDeleteWithoutFailure() async throws {
        let size = CGSize(width: 466, height: 678)
        let added = ImportsModel.fixture("added")
        try await LiveAccessibility.host(ImportFlowView(model: added), size: size) { view in
            added.close()
            try await Task.sleep(for: .milliseconds(150))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Added") }, "Closing keeps showing Added: \(labels)")
            XCTAssertFalse(labels.contains { $0.contains("Didn't finish") }, "No failure copy while closing: \(labels)")
            XCTAssertFalse(labels.contains { $0.contains("Nothing was added") }, "No failure copy while closing: \(labels)")
        }
        let failed = ImportsModel.fixture("failed")
        try await LiveAccessibility.host(ImportFlowView(model: failed), size: size) { view in
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Didn't finish") }, "A real failure still shows: \(labels)")
        }
        let deleting = ImportsModel.fixture("delete")
        try await LiveAccessibility.host(ImportFlowView(model: deleting), size: size) { view in
            deleting.cancel()
            try await Task.sleep(for: .milliseconds(150))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains("Delete this import?") }, "Cancelling Delete keeps showing Delete: \(labels)")
            XCTAssertFalse(labels.contains { $0.contains("Didn't finish") }, "No failure copy after Cancel: \(labels)")
        }
    }

    /// Pasting text with no date: opening the picker chooses the date and time it shows, so Add stays available.
    func testOpeningPickerForTextChoosesTheShownDateAndEnablesAdd() async throws {
        let f = try ImportFixture()
        let model = ImportsModel(placement: f.placement); model.ready = true
        model.paste("Nora: Let's plan a neighborhood picnic.\nKai: I'll bring a blanket.")
        try await waitFor { model.screen == .check }
        XCTAssertTrue(model.isText); XCTAssertNil(model.evidence); XCTAssertTrue(model.canAdd)
        model.togglePicker()
        XCTAssertTrue(model.pickerOpen)
        let chosen = try XCTUnwrap(model.evidence)
        XCTAssertEqual(chosen.source, "owner")
        XCTAssertEqual(chosen.start, model.pickerDraft)
        XCTAssertTrue(model.canAdd, "The date and time the open picker shows are chosen, so Add is enabled")
        model.clearTime()
        XCTAssertNil(model.evidence); XCTAssertFalse(model.pickerOpen); XCTAssertTrue(model.canAdd)
    }
}
