import XCTest
@testable import Recap

/// Opus M2 / Codex: a failed voice read or edit is said, and never looks like a forgotten voice.
@MainActor final class PersonVoiceModelTests: XCTestCase {
    struct Failure: Error {}
    final class Store: VoiceProfileReading {
        var fails = false
        var forgotten = false
        func profile(personID: Int64) throws -> VoiceProfileSummary? {
            if fails { throw Failure() }
            return VoiceProfileSummary(personID: personID, samples: 4, seconds: 40, recognizesAutomatically: true)
        }
        func voiceClips(personID: Int64, limit: Int) throws -> [VoiceClip] { [] }
        func removeClip(turnID: Int64, personID: Int64) throws { throw Failure() }
        func forgetVoice(personID: Int64) throws { if fails { throw Failure() }; forgotten = true }
        func recognizedConversations(personID: Int64) throws -> Int { 12 }
    }

    func testFailedReloadKeepsTheLastVoiceAndSaysSo() async {
        let store = Store(), model = PersonVoiceModel(personID: 7, store: store, name: "Nora")
        await model.reload()
        XCTAssertEqual(model.status, "Recognizes automatically")
        XCTAssertEqual(model.conversations, 12)
        XCTAssertNil(model.loadError)
        store.fails = true
        await model.reload()
        XCTAssertNotNil(model.loadError)
        XCTAssertEqual(model.status, "Recognizes automatically", "the last good values stay")
        XCTAssertEqual(model.conversations, 12)
        store.fails = false
        await model.reload()
        XCTAssertNil(model.loadError)
    }

    func testFirstReadFailureIsNotShownAsNotLearned() async {
        let store = Store(); store.fails = true
        let model = PersonVoiceModel(personID: 7, store: store, name: "Nora")
        await model.reload()
        XCTAssertEqual(model.status, "Couldn’t load voice")
    }

    func testFailedForgetIsSaidAndDoesNotRefreshThePage() async {
        let store = Store(), model = PersonVoiceModel(personID: 7, store: store, name: "Nora")
        var edits = 0
        model.onEdited = { edits += 1 }
        await model.reload()
        store.fails = true
        await model.forget()
        XCTAssertEqual(model.toasts.current?.title, "Couldn’t unlink the voice")
        XCTAssertEqual(edits, 0)
        store.fails = false
        await model.forget()
        XCTAssertTrue(store.forgotten)
        XCTAssertEqual(edits, 1, "a real edit reloads the person page")
    }
}
