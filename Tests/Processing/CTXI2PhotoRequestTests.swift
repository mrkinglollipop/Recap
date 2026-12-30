import XCTest
import GRDB
@testable import Recap

/// CTXI2: the recap request with photos. With "Let Claude see photos" off, or no photo matched, the request is
/// byte for byte what it was before CTXI2; with photos, image blocks go before the text on every route that
/// takes images, and the stored body keeps identifiers only.
final class CTXI2PhotoRequestTests: XCTestCase {
    private let t0: Int64 = 1_000_000
    private static let schema = ProviderJSON.object(["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)])
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])

    override func tearDown() {
        PhotoContext.shared.register(nil)
        super.tearDown()
    }

    private func routes() -> [ConversationBuilder.JobSettings] {
        [.init(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low"),
         .init(provider: "anthropic", model: ClaudeAPI.models[0], effort: "low")]
    }

    /// The first part's stored body for one conversation built under `settings`, with the two switches as given.
    private func build(_ settings: ConversationBuilder.JobSettings, show: Bool, claude: Bool, photos: [PhotoCandidate]) throws -> (QueueFixture, Int64, ProcessingQueue.Prepared) {
        let fixture = try QueueFixture()
        fixture.settings = settings
        let defaults = try AccountSettings(database: fixture.database)
        defaults.set(show, forKey: PhotoPreferences.showKey)
        defaults.set(claude, forKey: PhotoPreferences.claudeKey)
        PhotoContext.shared.register(FixturePhotoLibrary(photos, images: Dictionary(uniqueKeysWithValues: photos.map { ($0.id, jpeg) })))
        let conversation = try fixture.conversation([("We looked at the kitchen tiles", t0, t0 + 60_000)])
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        return (fixture, conversation, prepared)
    }

    private func userContent(_ body: Data) throws -> Any? {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap((object["messages"] ?? object["input"]) as? [[String: Any]])
        return messages.first { $0["role"] as? String == "user" }?["content"]
    }

    func testOffOrNoPhotosIsByteIdenticalOnEveryRoute() throws {
        let inWindow = [PhotoCandidate(id: "TILE-1/L0/001", created: t0 + 30_000)]
        for settings in routes() {
            let off = try build(settings, show: true, claude: false, photos: inWindow).2.body
            let showOnly = try build(settings, show: false, claude: true, photos: inWindow).2.body
            let none = try build(settings, show: true, claude: true, photos: []).2.body
            let outside = try build(settings, show: true, claude: true, photos: [PhotoCandidate(id: "LATER/L0/001", created: t0 + 3_600_000)]).2.body
            let screenshot = try build(settings, show: true, claude: true, photos: [PhotoCandidate(id: "SHOT/L0/001", created: t0 + 30_000, kind: .screenshot)]).2.body
            XCTAssertEqual(showOnly, off, settings.provider)
            XCTAssertEqual(none, off, "\(settings.provider): on with no photo is today's request")
            XCTAssertEqual(outside, off, settings.provider)
            XCTAssertEqual(screenshot, off, settings.provider)
            XCTAssertTrue(try userContent(off) is String, "\(settings.provider): the input stays one string")
            XCTAssertTrue(PhotoAttachments.identifiers(in: off).isEmpty)
        }
    }

    func testPhotosGoBeforeTheTextAndTheStoredBodyHoldsIdentifiersOnly() throws {
        let photos = [PhotoCandidate(id: "TILE-1/L0/001", created: t0 + 10_000), PhotoCandidate(id: "TILE-2/L0/001", created: t0 + 40_000)]
        for settings in routes() {
            let off = try build(settings, show: true, claude: false, photos: photos).2.body
            let (fixture, conversation, prepared) = try build(settings, show: true, claude: true, photos: photos)
            let on = prepared.body
            XCTAssertEqual(PhotoAttachments.identifiers(in: on), ["TILE-1/L0/001", "TILE-2/L0/001"], settings.provider)
            XCTAssertEqual(try fixture.jobs(conversation).first?.requestBody, on)
            XCTAssertFalse(String(decoding: on, as: UTF8.self).contains(jpeg.base64EncodedString()), "no photo bytes are stored")
            let blocks = try XCTUnwrap(try userContent(on) as? [[String: Any]], settings.provider)
            XCTAssertEqual(blocks.count, 3)
            XCTAssertEqual(blocks.last?["text"] as? String, try userContent(off) as? String, "\(settings.provider): the same text, after the images")
            XCTAssertEqual(blocks.first?["type"] as? String, settings.provider == "anthropic" ? "image" : "image_url")
        }
    }

    func testExpandSendsTheJPEGAndLeavesOutAPhotoThatIsGone() async throws {
        let request = StructuredRequest(model: ClaudeAPI.models[0], system: "Static", input: "c1 Hello", schemaName: "fixture",
                                        schema: Self.schema, photos: ["A/L0/001", "GONE/L0/001"])
        let library = FixturePhotoLibrary([], images: ["A/L0/001": jpeg])
        let adapters: [(String, any ProviderAdapter)] = [("anthropic", ClaudeProviderAdapter()), ("openrouter", OpenRouterProviderAdapter()), ("openai", OpenAIProviderAdapter()), ("xai", XAIProviderAdapter())]
        for (name, adapter) in adapters {
            var routed = request
            if name == "openrouter" { routed.model = "anthropic/claude-opus-5.5" }
            if name == "openai" { routed.model = OpenAIAPI.models[0] }
            if name == "xai" { routed.model = ProcessingProvider.xai.defaultModel }
            let stored = try adapter.body(for: routed)
            let sent = await PhotoAttachments.expand(stored, library: library)
            XCTAssertTrue(PhotoAttachments.identifiers(in: sent).isEmpty, name)
            let text = String(decoding: sent, as: UTF8.self)
            XCTAssertTrue(text.contains(jpeg.base64EncodedString()), name)
            let blocks = try XCTUnwrap(try userContent(sent) as? [[String: Any]], name)
            XCTAssertEqual(blocks.count, 2, "\(name): the photo that is gone is left out, the text stays")
            let plain = try adapter.body(for: StructuredRequest(model: routed.model, system: "Static", input: "c1 Hello", schemaName: "fixture", schema: Self.schema))
            let off = await PhotoAttachments.expand(plain, library: library)
            XCTAssertEqual(off, plain, "\(name): a body with no photo is sent as it is")
            XCTAssertTrue(try userContent(off) is String, "\(name): no photos, nothing to expand")
        }
        let noAccess = FixturePhotoLibrary([], canRead: false, images: ["A/L0/001": jpeg])
        let claudeBody = try ClaudeProviderAdapter().body(for: request)
        let withoutAccess = await PhotoAttachments.expand(claudeBody, library: noAccess)
        let remaining = try userContent(withoutAccess) as? [[String: Any]]
        XCTAssertEqual(remaining?.count, 1, "access off at send: only the text goes")
    }

    func testServerEnvelopeUsesTheSameExpandedBodyAndProviderWire() async throws {
        for settings in routes() {
            let photo = PhotoCandidate(id: "TILE/L0/001", created: t0 + 30_000)
            let prepared = try build(settings, show: true, claude: true, photos: [photo]).2
            let library = FixturePhotoLibrary([photo], images: [photo.id: jpeg])
            let body = await PhotoAttachments.expand(prepared.body, library: library)
            var request = try ProcessingWire.request(provider: prepared.provider, key: TestProviderSecrets.value)
            request.httpBody = body
            let account = prepared.provider.hasAccounts ? "fixture-account" : nil
            let frame = try ServerFirstRecapRequest.envelope(request, provider: prepared.provider, account: account)
            let length = Int(try frame.integer(at: 0, as: UInt32.self, bigEndian: true))
            let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.subdata(in: 4..<(4 + length))) as? [String: Any])
            XCTAssertEqual(metadata["endpoint"] as? String, request.url?.absoluteString)
            XCTAssertEqual(metadata["headers"] as? [String: String], request.allHTTPHeaderFields)
            XCTAssertEqual(metadata["account"] as? String, account)
            XCTAssertEqual(frame.subdata(in: (4 + length)..<frame.count), body)
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains(jpeg.base64EncodedString()))
        }
    }

    /// Codex P1/P2 on #276: a photo left out at send (gone, or a photo switch turned off since the body was
    /// built: library nil) is reported, and dropping it from the stored body leaves exactly the photos sent.
    func testLeftOutPhotosAreReportedAndDroppedFromTheStoredBody() async throws {
        let request = StructuredRequest(model: ClaudeAPI.models[0], system: "Static", input: "c1 Hello", schemaName: "fixture",
                                        schema: Self.schema, photos: ["A/L0/001", "GONE/L0/001"])
        let stored = try ClaudeProviderAdapter().body(for: request)
        let library = FixturePhotoLibrary([], images: ["A/L0/001": jpeg])
        let sent = await PhotoAttachments.expandReporting(stored, library: library)
        XCTAssertEqual(sent.missing, ["GONE/L0/001"])
        XCTAssertEqual(PhotoAttachments.identifiers(in: PhotoAttachments.removing(sent.missing, from: stored)), ["A/L0/001"])
        let withdrawn = await PhotoAttachments.expandReporting(stored, library: nil)
        XCTAssertEqual(withdrawn.missing, ["A/L0/001", "GONE/L0/001"])
        XCTAssertEqual(try (userContent(withdrawn.body) as? [[String: Any]])?.count, 1, "consent withdrawn: only the text goes")
        XCTAssertTrue(PhotoAttachments.identifiers(in: PhotoAttachments.removing(withdrawn.missing, from: stored)).isEmpty)
    }

    func testOpenRouterBatchTurnsPartsIntoResponsesInputAndLeavesStringsAlone() throws {
        var request = StructuredRequest(model: "anthropic/claude-opus-5.5", system: "Static", input: "c1 Hello", schemaName: "fixture",
                                        schema: Self.schema)
        let plain = try OpenRouterProviderAdapter().body(for: request)
        request.photos = ["A/L0/001"]
        let photo = try OpenRouterProviderAdapter().body(for: request)
        let create = try OpenRouterBatchWire.create(key: TestProviderSecrets.value, name: "n", model: request.model,
                                                    lines: [ProcessingQueue.batchLine(key: "one", body: plain), ProcessingQueue.batchLine(key: "two", body: photo)])
        let root = try JSONDecoder().decode(ProviderJSON.self, from: XCTUnwrap(create.httpBody))
        let requests = try XCTUnwrap(root["requests"]?.array)
        XCTAssertEqual(requests[0]["body"]?["input"]?.array?[1]["content"], .string("c1 Hello"))
        let parts = try XCTUnwrap(requests[1]["body"]?["input"]?.array?[1]["content"]?.array)
        XCTAssertEqual(parts.map { $0["type"]?.string }, ["input_image", "input_text"])
        XCTAssertEqual(parts[1]["text"], .string("c1 Hello"))
    }

    func testTheRecapRecordsWhichPhotosClaudeSaw() throws {
        let photos = [PhotoCandidate(id: "TILE-1/L0/001", created: t0 + 10_000)]
        let (fixture, conversation, prepared) = try build(routes()[0], show: true, claude: true, photos: photos)
        XCTAssertEqual(PhotoAttachments.identifiers(in: prepared.body), ["TILE-1/L0/001"])
        XCTAssertEqual(try fixture.respond(prepared, extraction(items: [XItem(text: "Tiles chosen")])), .received)
        try fixture.queue.applyReady()
        let sent = try fixture.database.queue.read { try ConversationPhotos.sent($0, conversation: conversation) }
        XCTAssertEqual(sent, ["TILE-1/L0/001"])
    }

    func testClaudeSeesAtMostSix() throws {
        let photos = (0..<20).map { PhotoCandidate(id: "P\($0)/L0/001", created: t0 + Int64($0) * 3_000) }
        let body = try build(routes()[1], show: true, claude: true, photos: photos).2.body
        XCTAssertEqual(PhotoAttachments.identifiers(in: body).count, 6)
    }
}
