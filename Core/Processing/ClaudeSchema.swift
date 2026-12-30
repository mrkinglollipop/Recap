import Foundation

/// Anthropic rejects numeric/string bounds and maxItems. Keep their instructions in descriptions;
/// Recap's existing extraction/rollup parsers continue enforcing the original contract locally.
enum ClaudeSchema {
    static func supported(_ value: ProviderJSON) -> ProviderJSON {
        switch value {
        case .array(let array): return .array(array.map(supported))
        case .object(let object):
            // Property names are data, so only recurse into schema-valued keywords.
            var result = object
            if case .object(let properties)? = object["properties"] { result["properties"] = .object(properties.mapValues(supported)) }
            for key in ["items", "anyOf", "allOf", "oneOf", "$defs", "definitions"] {
                if let child = object[key] { result[key] = supported(child) }
            }
            var notes: [String] = []
            for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf", "minLength", "maxLength", "maxItems", "uniqueItems"] {
                if let constraint = result.removeValue(forKey: key) { notes.append("\(key): \(String(decoding: try! JSONEncoder().encode(constraint), as: UTF8.self))") }
            }
            if let minimum = result["minItems"]?.integer, minimum > 1 {
                result.removeValue(forKey: "minItems"); notes.append("minItems: \(minimum)")
            }
            if !notes.isEmpty { result["description"] = .string(([object["description"]?.string].compactMap { $0 } + notes).joined(separator: "; ")) }
            return .object(result)
        default: return value
        }
    }
    /// Required-property order is intentional (evidence precedes labels). JSONSerialization's
    /// sortedKeys would alphabetize properties; render that object in the contract's required order.
    static func bytes(_ value: ProviderJSON) throws -> Data {
        func render(_ value: ProviderJSON) throws -> String {
            switch value {
            case .object(let object):
                let required = object["required"]?.array?.compactMap(\.string) ?? []
                let members = try object.keys.sorted().map { key -> String in
                    let encodedKey = String(decoding: try JSONEncoder().encode(key), as: UTF8.self)
                    if key == "properties", case .object(let properties)? = object[key] {
                        let names = required.filter { properties[$0] != nil } + properties.keys.filter { !required.contains($0) }.sorted()
                        let entries = try names.map { name in String(decoding: try JSONEncoder().encode(name), as: UTF8.self) + ":" + (try render(properties[name]!)) }
                        return encodedKey + ":{" + entries.joined(separator: ",") + "}"
                    }
                    return encodedKey + ":" + (try render(object[key]!))
                }
                return "{" + members.joined(separator: ",") + "}"
            case .array(let array): return "[" + (try array.map(render)).joined(separator: ",") + "]"
            default: return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            }
        }
        return Data(try render(supported(value)).utf8)
    }
}
