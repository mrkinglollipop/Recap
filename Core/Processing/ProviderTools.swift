import Foundation

struct ProviderToolDefinition {
    let name: String
    let description: String
    let parameters: ProviderJSON
}
struct ProviderToolCall: Equatable {
    let callID: String
    let name: String
    let arguments: String
}
struct ProviderToolTurn {
    struct Output { let callID: String; let output: String }
    /// xAI output elements, or OpenRouter's one assistant message. Memory only.
    let rawOutputs: [Data]
    let outputs: [Output]
}
struct ProviderServerTool {
    let type: String
    let parameters: ProviderJSON
}
struct ProviderToolRequest {
    let tools: [ProviderToolDefinition]
    let serverTools: [ProviderServerTool]
    let priorTurns: [ProviderToolTurn]
}
struct ProviderToolRound {
    struct Annotation: Equatable { let url: String; let title: String; let start: Int; let end: Int }
    struct ShellFile: Equatable { let containerID: String; let path: String }
    let calls: [ProviderToolCall]
    let text: String
    let incomplete: Bool
    let annotations: [Annotation]
    let images: [Data]
    let imageTitles: [String]
    let files: [ShellFile]
    let rawOutputs: [Data]
    let usage: ProviderUsage
    let cost: ProviderCost
    let responseID: String?
    var continuation = false
    var contextWindowExceeded = false
}

/// A strict, bounded JSON range parser. Ranges refer to the original bytes, including every escape
/// and the provider's key order. Duplicate object keys are refused rather than interpreted differently
/// by the scanner and JSONDecoder. No provider string is decoded and encoded for replay.
enum ProviderRawJSON {
    private indirect enum Value {
        case object(Range<Int>, [String: Value]), array(Range<Int>, [Value]), scalar(Range<Int>)
        var range: Range<Int> {
            switch self { case .object(let r, _), .array(let r, _), .scalar(let r): return r }
        }
        subscript(_ key: String) -> Value? { if case .object(_, let v) = self { return v[key] }; return nil }
        var elements: [Value]? { if case .array(_, let v) = self { return v }; return nil }
    }
    static func arrayElements(_ data: Data, key: String) -> [Data]? {
        guard let value = parsed(data), let list = value[key]?.elements else { return nil }
        return list.map { data.subdata(in: $0.range) }
    }
    static func object(_ data: Data, key: String) -> Data? {
        guard let value = parsed(data), let member = value[key], case .object = member else { return nil }
        return data.subdata(in: member.range)
    }
    static func firstChoiceMessage(_ data: Data) -> Data? {
        guard let value = parsed(data), let message = value["choices"]?.elements?.first?["message"],
              case .object = message else { return nil }
        return data.subdata(in: message.range)
    }
    static func isObject(_ data: Data) -> Bool {
        guard let value = parsed(data), case .object = value else { return false }; return true
    }
    private static func parsed(_ data: Data) -> Value? {
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        var scanner = Scanner(bytes: Array(data))
        guard let value = scanner.value(depth: 0) else { return nil }
        scanner.space()
        return scanner.index == scanner.bytes.count ? value : nil
    }
    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        mutating func space() { while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        mutating func take(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }; index += 1; return true
        }
        mutating func string() -> String? {
            let start = index
            guard take(34) else { return nil }
            while index < bytes.count {
                let c = bytes[index]; index += 1
                if c == 34 { return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index])) }
                if c < 32 { return nil }
                if c == 92 {
                    guard index < bytes.count else { return nil }
                    let escape = bytes[index]; index += 1
                    if escape == 117 {
                        guard index + 4 <= bytes.count, bytes[index..<index+4].allSatisfy({
                            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                        }) else { return nil }; index += 4
                    } else if ![34, 92, 47, 98, 102, 110, 114, 116].contains(escape) { return nil }
                }
            }
            return nil
        }
        mutating func value(depth: Int) -> Value? {
            guard depth < 128 else { return nil }
            space(); let start = index
            guard index < bytes.count else { return nil }
            if take(123) {
                var members: [String: Value] = [:]; space()
                if take(125) { return .object(start..<index, members) }
                while true {
                    space(); guard let key = string(), members[key] == nil else { return nil }
                    space(); guard take(58), let child = value(depth: depth + 1) else { return nil }
                    members[key] = child; space()
                    if take(125) { return .object(start..<index, members) }
                    guard take(44) else { return nil }
                }
            }
            if take(91) {
                var elements: [Value] = []; space()
                if take(93) { return .array(start..<index, elements) }
                while true {
                    guard let child = value(depth: depth + 1) else { return nil }; elements.append(child); space()
                    if take(93) { return .array(start..<index, elements) }
                    guard take(44) else { return nil }
                }
            }
            if bytes[index] == 34 { guard string() != nil else { return nil }; return .scalar(start..<index) }
            for word in ["true", "false", "null"] {
                let literal = Array(word.utf8)
                if bytes[index...].starts(with: literal) { index += literal.count; return .scalar(start..<index) }
            }
            _ = take(45)
            if !take(48) {
                guard index < bytes.count, (49...57).contains(bytes[index]) else { return nil }
                repeat { index += 1 } while index < bytes.count && (48...57).contains(bytes[index])
            }
            if take(46) {
                let digits = index
                while index < bytes.count && (48...57).contains(bytes[index]) { index += 1 }
                guard index > digits else { return nil }
            }
            if take(101) || take(69) {
                if !take(43) { _ = take(45) }
                let digits = index
                while index < bytes.count && (48...57).contains(bytes[index]) { index += 1 }
                guard index > digits else { return nil }
            }
            return .scalar(start..<index)
        }
    }
}
