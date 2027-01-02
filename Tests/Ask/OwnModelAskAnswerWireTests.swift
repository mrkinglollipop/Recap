import Foundation
import XCTest
@testable import Recap

final class OwnModelAskAnswerWireTests: XCTestCase {
    private func assertRejected(_ text: String, evidenceCount: Int = 2) {
        XCTAssertThrowsError(try OwnModelAskAnswerWire.answer(text, evidenceCount: evidenceCount),
                             "Expected rejection for: \(text)") { error in
            XCTAssertEqual(error as? OwnModelError, .invalidReply, "Expected invalidReply for: \(text)")
        }
    }

    func testBodyIncludesNumberedEvidenceAndHistoryWithoutToolsOrSharedInstructions() throws {
        let history = [
            OwnModelAskAnswerWire.Turn(question: "What about the deck?", answer: "We discussed the deck banana plans."),
            OwnModelAskAnswerWire.Turn(question: "Anything else?", answer: "Nothing else.")
        ]
        let evidence = [
            OwnModelAskAnswerWire.Evidence(label: "Dan", quote: "Dan: deck banana plans"),
            OwnModelAskAnswerWire.Evidence(label: "Maya", quote: "Maya: moved the review to Tuesday")
        ]
        let body = try OwnModelAskAnswerWire.body(model: "fixture-model", context: 16_384,
                                                  question: "What did Dan say about the banana plans?",
                                                  history: history, evidence: evidence)
        XCTAssertEqual(body["model"] as? String, "fixture-model")
        XCTAssertEqual(body["stream"] as? Bool, false)
        let cap = try XCTUnwrap(body["max_tokens"] as? Int)
        XCTAssertGreaterThan(cap, 0)
        XCTAssertNil(body["tools"])
        XCTAssertNil(body["tool_choice"])

        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["system", "user"])
        let system = try XCTUnwrap(messages[0]["content"] as? String)
        XCTAssertTrue(system.contains("brief"))
        XCTAssertTrue(system.contains("not evidence"))
        XCTAssertTrue(system.contains("cannot answer"))
        XCTAssertTrue(system.contains("contradictory"))
        XCTAssertTrue(system.contains(#""answer":null"#))
        XCTAssertTrue(system.contains(#""sources":[]"#))
        XCTAssertTrue(system.contains("[s1]"))
        XCTAssertFalse(system.contains("Personal-model rules"))

        let user = try XCTUnwrap(messages[1]["content"] as? String)
        XCTAssertTrue(user.contains("Question:\nWhat did Dan say about the banana plans?"))
        XCTAssertTrue(user.contains("Earlier conversation (context only, not evidence):"))
        XCTAssertTrue(user.contains("What about the deck?"))
        XCTAssertTrue(user.contains("We discussed the deck banana plans."))
        XCTAssertTrue(user.contains("Numbered evidence:"))
        let first = try XCTUnwrap(user.range(of: "1. Dan\nDan: deck banana plans"))
        let second = try XCTUnwrap(user.range(of: "2. Maya\nMaya: moved the review to Tuesday"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertTrue(user.contains("What did Dan say about the banana plans?"))
    }

    func testBodyDoesNotTruncateInputsAndEnforcesMultibyteContextBudget() throws {
        let short = try OwnModelAskAnswerWire.body(model: "fixture", context: 1024, question: "Hi",
                                                   history: [], evidence: [.init(label: "A", quote: "A: yes")])
        XCTAssertGreaterThan((short["max_tokens"] as? Int) ?? 0, 0)

        let longQuestion = "Why did " + String(repeating: "🙂", count: 300) + " happen?"
        let longQuote = "He wrote {\"answer\":\"x\"} and (notes) — " + String(repeating: "🙂", count: 200)
        let body = try OwnModelAskAnswerWire.body(
            model: "fixture", context: 16_384, question: longQuestion,
            history: [.init(question: "Earlier?", answer: "Earlier answer.")],
            evidence: [.init(label: "Note", quote: longQuote)])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let user = try XCTUnwrap(messages[1]["content"] as? String)
        XCTAssertTrue(user.contains(longQuestion))
        XCTAssertTrue(user.contains(longQuote))

        let bigQuestion = "Why did " + String(repeating: "🙂", count: 300) + " happen?"
        XCTAssertThrowsError(try OwnModelAskAnswerWire.body(
            model: "fixture", context: 1024, question: bigQuestion, history: [],
            evidence: [.init(label: "A", quote: "A: yes")])) {
            XCTAssertEqual($0 as? OwnModelError, .contextLimit)
        }
        let bigEvidence = OwnModelAskAnswerWire.Evidence(label: "A",
            quote: "A: " + String(repeating: "界", count: 300))
        XCTAssertThrowsError(try OwnModelAskAnswerWire.body(
            model: "fixture", context: 1024, question: "A?", history: [], evidence: [bigEvidence])) {
            XCTAssertEqual($0 as? OwnModelError, .contextLimit)
        }
        let bigHistory = [OwnModelAskAnswerWire.Turn(question: String(repeating: "🙂", count: 300),
                                                     answer: "Earlier answer.")]
        XCTAssertThrowsError(try OwnModelAskAnswerWire.body(
            model: "fixture", context: 1024, question: "A?", history: bigHistory,
            evidence: [.init(label: "A", quote: "A: yes")])) {
            XCTAssertEqual($0 as? OwnModelError, .contextLimit)
        }

        let defaulted = try OwnModelAskAnswerWire.body(
            model: "fixture", context: nil, question: "Short?", history: [],
            evidence: [.init(label: "A", quote: "A: yes")])
        XCTAssertGreaterThan((defaulted["max_tokens"] as? Int) ?? 0, 0)
    }

    func testAnswerReturnsSupportedAndNotFoundWithDeduplicatedOrderedCitations() throws {
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"Dan mentioned the deck.","sources":[2,1,2]}"#, evidenceCount: 3),
            .supported(text: "Dan mentioned the deck.", citations: [2, 1]))
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"He wrote {x} and (y): 50%.","sources":[1]}"#, evidenceCount: 2),
            .supported(text: "He wrote {x} and (y): 50%.", citations: [1]))
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"  Padded answer.  ","sources":[2]}"#, evidenceCount: 2),
            .supported(text: "Padded answer.", citations: [2]))
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"Bare fence.","sources":[1]}"#.wrappedInBareFence, evidenceCount: 1),
            .supported(text: "Bare fence.", citations: [1]))
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"JSON fence.","sources":[1]}"#.wrappedInJSONFence, evidenceCount: 1),
            .supported(text: "JSON fence.", citations: [1]))
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":null,"sources":[]}"#, evidenceCount: 3), .notFound)
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":null,"sources":[]}"#, evidenceCount: 0), .notFound)
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"One.","sources":[1.0]}"#, evidenceCount: 1),
            .supported(text: "One.", citations: [1]))
    }

    func testAnswerAcceptsOnlyOneCompleteJSONFence() {
        assertRejected("")
        assertRejected("   \n\t ")
        assertRejected(#"{"answer":"x","sources":[1]}"# + "\n```json\n{\"answer\":\"y\",\"sources\":[1]}\n```")
        assertRejected("Here is the answer:\n" + #"{"answer":"x","sources":[1]}"#)
        assertRejected(#"{"answer":"x","sources":[1]}"# + "\nThanks")
        assertRejected(#"{"answer":"x","sources":[1]}"#.wrappedInJSONFence + "\nMore")
        assertRejected("Before\n" + #"{"answer":"x","sources":[1]}"#.wrappedInJSONFence)
        assertRejected("```json\n" + #"{"answer":"x","sources":[1]}"#)
        assertRejected("```swift\n" + #"{"answer":"x","sources":[1]}"# + "\n```")
        assertRejected("```json\n" + #"{"answer":"x","sources":[1]}"# + "\n```\n```")
        assertRejected("```json\n[1]\n```")
        assertRejected("```json\n```")
    }

    func testAnswerRejectsMalformedShapesAndRawToolJSON() {
        for text in [
            "not json",
            "[]",
            "null",
            "42",
            #"{"answer":"x","sources":[1]}"# + " trailing",
            #"{"answer":"x","sources":[1],"extra":true}"#,
            #"{"answer":"x","sources":[1],"tool_calls":[]}"#,
            #"{"answer":"x"}"#,
            #"{"sources":[1]}"#,
            #"{"answer":"x","sources":null}"#,
            #"{"answer":"x","sources":"1"}"#,
            #"{"answer":"x","sources":{"1":1}}"#,
            #"{"answer":"","sources":[1]}"#,
            #"{"answer":"   ","sources":[1]}"#,
            #"{"answer":123,"sources":[1]}"#,
            #"{"answer":true,"sources":[1]}"#,
            #"{"answer":["x"],"sources":[1]}"#,
            #"{"answer":{"text":"x"},"sources":[1]}"#,
            #"{"answer":null,"sources":[1]}"#,
            #"{"answer":"x","sources":[]}"#,
            #"{"answer":"x","sources":[1]"#,
            #"{"answer":"x","sources":[1]}{"answer":"y","sources":[1]}"#,
            // Raw tool JSON from the previous Ask wire must not be accepted as an answer.
            #"{"name":"read","arguments":{"what":"conversation","id":"1"}}"#,
            #"{"name":"search","parameters":{"query":"deck banana"}}"#,
            #"{"name":"save_file","arguments":{}}"#,
            #"{"tool_calls":[{"id":"c1","type":"function","function":{"name":"read","arguments":"{}"}}]}"#,
            #"<tool_call>{"name":"read","arguments":{}}</tool_call>"#,
            "search({\"query\":\"deck\"})",
            #"{"answer":"x","sources":[1]}"#.wrappedInJSONFence.replacingOccurrences(of: "```json", with: "```json\n```")
        ] {
            assertRejected(text)
        }
    }

    func testAnswerValidatesCitationsStrictlyAndRejectsZeroEvidenceAnswers() {
        for sources in [
            #"["1"]"#, "[true]", "[false]", "[1.5]", "[0]", "[-1]", "[3]", "[2.5]",
            "[null]", "[{}]", "[[1]]", "[1e100]"
        ] {
            assertRejected(#"{"answer":"x","sources":"# + sources + "}", evidenceCount: 2)
        }
        assertRejected(#"{"answer":"x","sources":[1]}"#, evidenceCount: 0)
        assertRejected(#"{"answer":"x","sources":[]}"#, evidenceCount: 0)
        assertRejected(#"{"answer":"x","sources":[1]}"#, evidenceCount: -1)
        assertRejected(#"{"answer":null,"sources":[1]}"#, evidenceCount: 2)
        XCTAssertEqual(try OwnModelAskAnswerWire.answer(
            #"{"answer":"Okay.","sources":[2]}"#, evidenceCount: 2),
            .supported(text: "Okay.", citations: [2]))
    }

    func testAnswerRejectsFakeCitationSyntaxWithoutDisallowingOrdinaryPunctuation() throws {
        for answerText in [
            "It starts at seven [1].",
            "They agreed [1, 2] on Tuesday.",
            "Dan said so [s1].",
            "The venue is Maple Pier (s2).",
            "Maya confirmed [a2].",
            "The note says [source 1].",
            "The note says [evidence: 2].",
            "The note says [2, 1]."
        ] {
            let encoded = try JSONSerialization.data(withJSONObject: [
                "answer": answerText, "sources": [1]
            ])
            assertRejected(String(decoding: encoded, as: UTF8.self))
        }
        for answerText in [
            "He said {yes} (twice): 50% — [draft].",
            "Use [brackets] and (parentheses), not code.",
            "Cost is $5; version 2.0; items [alpha] and [beta].",
            "A range 1–2 and [1.2] are ordinary text.",
            "Check [x1] and 【1】 as plain labels."
        ] {
            let encoded = try JSONSerialization.data(withJSONObject: [
                "answer": answerText, "sources": [1]
            ])
            XCTAssertEqual(try OwnModelAskAnswerWire.answer(String(decoding: encoded, as: UTF8.self), evidenceCount: 1),
                           .supported(text: answerText, citations: [1]))
        }
    }
}

private extension String {
    var wrappedInBareFence: String { "```\n" + self + "\n```" }
    var wrappedInJSONFence: String { "```json\n" + self + "\n```" }
}