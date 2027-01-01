import XCTest
import GRDB
@testable import Recap

/// The personal summary route must not send a body whose source changed after it was built
/// (for example, by Forget during the model's metadata or warm-up request).
final class OwnModelPersonalSourceTests: ForgetTestCase {
    private struct UnusedSummaryClient: TopicSummaryClient {
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            XCTFail("The personal route must not call the next summary client")
            throw OwnModelError.unavailable
        }
    }

    private func metadataWithRunningContext() -> Data {
        Data(#"{"models":[{"key":"fixture","type":"llm","loaded_instances":[{"id":"fixture","config":{"context_length":8192}}]}]}"#.utf8)
    }

    private func chatReply(_ content: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": "stop", "message": ["content": content]]]
        ])
    }

    func testTopicSummaryRebuildsItsPersonalSourceAfterForgetDuringMetadata() async throws {
        let f = try ForgetFixture()
        let conversation = try f.conversation([("Cedar for the deck", at(0), at(10))])
        try f.extract(conversation, extraction(title: "Deck boards", gist: "Cedar costs $4,800", items: []))
        let store = PeopleTopicsStore(database: f.database, now: { f.now })
        let topic = try store.createTopic(title: "Deck")
        try store.add(conversation: conversation, toTopic: topic)
        let defaults = try AccountSettings(database: f.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"),
                               model: .init(id: "fixture", context: 8192), key: nil)
        let forgot = Flag()
        let chats = Box<[String]>([])
        let metadata = metadataWithRunningContext()
        let summaryReply = try chatReply(#"{"summary":"Cedar summary"}"#)
        let client = OwnModelClient { request, _, _ in
            if request.url?.path == "/api/v1/models", !forgot.value {
                _ = try f.commit(at(0), at(10))
                forgot.value = true
                return (200, metadata)
            }
            if request.url?.path == "/v1/chat/completions" {
                let body = try XCTUnwrap(request.httpBody)
                chats.value.append(String(decoding: body, as: UTF8.self))
                return (200, summaryReply)
            }
            return (404, Data())
        }
        let router = OwnModelSummaryRouter(next: UnusedSummaryClient(), selection: selection,
                                           onDeviceOnly: { false }, client: client)
        let service = TopicSummaryService(database: f.database, defaults: defaults, client: router, now: { f.now })
        do {
            _ = try await service.regenerate(topic: topic)
            XCTFail("A stale topic source must not be sent after Forget")
        } catch {}
        XCTAssertTrue(forgot.value, "The metadata request must have run and Forget must have committed")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [conversation]), 0,
                       "Forget must have removed the topic source")
        XCTAssertTrue(chats.value.isEmpty, "No stale topic source may be sent after Forget")
    }

    func testTemplateResultRebuildsItsPersonalSourceAfterForgetDuringMetadata() async throws {
        let f = try ForgetFixture()
        let conversation = try f.conversation([("Cedar for the deck", at(0), at(5)), ("Send the quote", at(6), at(10))])
        try f.extract(conversation, extraction(title: "Deck", gist: "Cedar", items: []))
        let defaults = try AccountSettings(database: f.database)
        let selection = OwnModelSelection(defaults: defaults, items: FakeArchiveSecItems())
        try selection.activate(endpoint: OwnModelEndpoint("https://desk.example.com"),
                               model: .init(id: "fixture", context: 8192), key: nil)
        let forgot = Flag()
        let chats = Box<[String]>([])
        let metadata = metadataWithRunningContext()
        let reply = try chatReply(#"{"intro":"Fixture","sections":[]}"#)
        let client = OwnModelClient { request, _, _ in
            if request.url?.path == "/api/v1/models", !forgot.value {
                _ = try f.commit(at(0), at(10))
                forgot.value = true
                return (200, metadata)
            }
            if request.url?.path == "/v1/chat/completions" {
                let body = try XCTUnwrap(request.httpBody)
                chats.value.append(String(decoding: body, as: UTF8.self))
                return (200, reply)
            }
            return (404, Data())
        }
        let router = OwnModelSummaryRouter(next: UnusedSummaryClient(), selection: selection,
                                           onDeviceOnly: { false }, client: client)
        let template = RecapTemplate(uid: "tpl-source", name: "Meetings", outline: "Decisions · Follow-ups", role: nil)
        let service = TemplateResultService(database: f.database, defaults: defaults, client: router, now: { f.now })
        do {
            _ = try await service.generate(conversationID: conversation, template: template)
            XCTFail("A stale template source must not be sent after Forget")
        } catch {}
        XCTAssertTrue(forgot.value, "The metadata request must have run and Forget must have committed")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM conversation WHERE id=?", [conversation]), 0,
                       "Forget must have removed the template source")
        XCTAssertTrue(chats.value.isEmpty, "No stale template source may be sent after Forget")
    }
}
