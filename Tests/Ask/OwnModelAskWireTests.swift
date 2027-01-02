import XCTest
@testable import Recap

final class OwnModelAskWireTests: XCTestCase {
    func testToolRepliesStayPairedAndReplayOriginalArguments() throws {
        let call = OwnModelClient.ChatChoice.ToolCall(id: "fixture-call", type: "function",
                                                      function: .init(name: "read", arguments: #"{"what":"conversation","id":"42"}"#))
        let request = AskWireRequest(model: "not-the-selected-model", instructions: "Fixture", input: "What did we agree?")
        let tool = ProviderToolDefinition(name: "read", description: "Read fixture", parameters: .object(["type": .string("object")]))
        let prior = [OwnModelAskWire.Turn(text: nil, calls: [call], outputs: [.init(callID: call.id, output: "A fixture result")])]
        let body = try OwnModelAskWire.body(request: request, selectedModel: "personal-fixture", context: 16384, tools: [tool], prior: prior)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(body["model"] as? String, "personal-fixture")
        XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["system", "user", "assistant", "tool"])
        XCTAssertEqual(messages.last?["tool_call_id"] as? String, call.id)
        let returned = try XCTUnwrap((messages[2]["tool_calls"] as? [[String: Any]])?.first?["function"] as? [String: String])
        XCTAssertEqual(returned["arguments"], call.function.arguments)
    }

    func testQuestionAndToolEvidenceAreNotSilentlyCutToFit() {
        let request = AskWireRequest(model: "fixture", instructions: "Fixture", input: String(repeating: "🙂", count: 300))
        XCTAssertThrowsError(try OwnModelAskWire.body(request: request, selectedModel: "fixture", context: 1024, tools: [], prior: [])) {
            XCTAssertEqual($0 as? OwnModelError, .contextLimit)
        }
    }

    func testPersonalWireUsesPersonalSchemasAndOwnInstructions() throws {
        let request = AskWireRequest(model: "fixture", instructions: "Shared instructions: web search and immediate edits.", input: "Fixture question")
        let body = try OwnModelAskWire.body(request: request, selectedModel: "fixture", context: 32768,
                                            tools: AskTools.personalDefinitions, prior: [])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let system = try XCTUnwrap(messages.first?["content"] as? String)
        XCTAssertTrue(system.contains("Shared instructions"))
        XCTAssertTrue(system.contains("Personal-model rules"))
        XCTAssertTrue(system.contains("Do not search or imply web lookup"))
        XCTAssertTrue(system.contains("[s1]"))
        XCTAssertTrue(system.contains("Omit date filters unless the owner asked for a date"))
        XCTAssertTrue(system.contains("shorter exact phrase"))
        let functions = try XCTUnwrap(body["tools"] as? [[String: Any]])
        let names = Set(functions.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        XCTAssertTrue(names.contains("read")); XCTAssertTrue(names.contains("save_file")); XCTAssertTrue(names.contains("open_files"))
        for excluded in ["create_reminder", "create_event", "update_recap"] { XCTAssertFalse(names.contains(excluded), excluded) }
        let read = try XCTUnwrap(functions.first { ($0["function"] as? [String: Any])?["name"] as? String == "read" })
        let parameters = try XCTUnwrap((read["function"] as? [String: Any])?["parameters"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(parameters["required"] as? [String])), ["what", "id"])
        XCTAssertEqual(parameters["additionalProperties"] as? Bool, false)
        let search = try XCTUnwrap(functions.compactMap { $0["function"] as? [String: Any] }
            .first { $0["name"] as? String == "search" })
        XCTAssertTrue((search["description"] as? String)?.contains("exact words") == true)
        let searchParameters = try XCTUnwrap(search["parameters"] as? [String: Any])
        let properties = try XCTUnwrap(searchParameters["properties"] as? [String: [String: Any]])
        let items = try XCTUnwrap(properties["kinds"]?["items"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(items["enum"] as? [String])),
                       ["transcript", "summary", "item", "person", "topic", "place", "import", "file"])
    }

    func testTextualCallsOnlyRecoverCompleteStandaloneOfferedReaders() throws {
        let offered: Set<String> = ["read", "search", "list", "sql", "save_file"]
        func call(_ content: String) -> OwnModelAskWire.TextualCall { OwnModelAskWire.textualCall(content, offered: offered) }

        guard case .call(let name, let arguments) = call(#"  {"name":"read","arguments":{"what":"conversation","id":"1"}}  "#) else {
            return XCTFail("Expected a standalone read call")
        }
        XCTAssertEqual(name, "read")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["what"] as? String, "conversation"); XCTAssertEqual(parsed["id"] as? String, "1")

        guard case .call(let searchName, let searchArguments) = call(#"{"name":"search","parameters":{"query":"banana"}}"#) else {
            return XCTFail("Expected parameters shape")
        }
        XCTAssertEqual(searchName, "search")
        XCTAssertTrue(searchArguments.contains("banana"))

        let stringArguments = #"{"what":"conversation","id":"1"}"#
        let encodedString = try JSONSerialization.data(withJSONObject: ["name": "read", "arguments": stringArguments])
        guard case .call(let stringName, let decodedArguments) = OwnModelAskWire.textualCall(String(decoding: encodedString, as: UTF8.self), offered: offered) else {
            return XCTFail("Expected JSON-string arguments shape")
        }
        XCTAssertEqual(stringName, "read"); XCTAssertEqual(decodedArguments, stringArguments)

        guard case .call(let fencedName, let fencedArguments) = call("```json\n" + #"{"name":"read","arguments":{"what":"conversation","id":"1"}}"# + "\n```") else {
            return XCTFail("Expected one whole json fence around a complete read call")
        }
        XCTAssertEqual(fencedName, "read"); XCTAssertTrue(fencedArguments.contains("conversation"))
        guard case .call(let bareFenceName, _) = call("```\n" + #"{"name":"search","parameters":{"query":"banana"}}"# + "\n```") else {
            return XCTFail("Expected one whole bare fence around a complete read call")
        }
        XCTAssertEqual(bareFenceName, "search")

        XCTAssertEqual(OwnModelAskWire.textualCall(
            #"{"name":"read","arguments":{"what":"conversation","id":"1"}}"#, offered: ["search"]), .leakage)
        let rejected = [
            #"{"name":"save_file","arguments":{}}"#,
            #"{"name":"create_reminder","parameters":{}}"#,
            #"{"name":"nope","arguments":{}}"#,
            "I was unable to find it. {\"name\": \"search\", \"parameters\": {\"query\": \"x\"}}",
            "Here it is: {\"name\":\"read\",\"arguments\":{\"what\":\"conversation\",\"id\":\"1\"}}",
            #"{"name":"search","parameters":{"query":"x""#,
            #"{"name":"search","parameters":{}}{"name":"read","arguments":{}}"#,
            #"[{"name":"read","arguments":{}}]"#,
            "Here is a fence:\n```json\n{\"name\":\"read\",\"arguments\":{}}\n```",
            "```json\n{\"name\":\"search\"",
            "```json\n{\"name\":\"read\",\"arguments\":{\"what\":\"conversation\",\"id\":\"1\"}}",
            #"{"name":"read","arguments":{"what":"conversation"},"extra":true}"#,
            #"{"name":"read","arguments":{},"parameters":{}}"#,
            #"{"name":"read","arguments":[]}"#,
            #"{"name":"read"}"#
        ]
        for content in rejected {
            XCTAssertEqual(call(content), .leakage, content)
        }
        XCTAssertEqual(call("Dan agreed to bring the deck. [s1]"), .none)
        XCTAssertEqual(call(#"{"summary":"ok"}"#), .none)
        XCTAssertEqual(call(#"The "name" and "parameters" fields describe a tool."#), .none)
        XCTAssertEqual(call("```swift\nlet value = 1\n```"), .none)
        XCTAssertEqual(call("```json\n{\"name\":\"Alice\"}\n```"), .none)
        XCTAssertEqual(call("   "), .none)
    }
}
