import Foundation

enum AskServerTools {
    /// Hosted tools for an Ask round. None of them searches the web: Ask's own `web_search` tool
    /// checks each query in code first (Audit 2 #19). Fusion is left out because its panel models
    /// search the web by default.
    static func tools(model: String) -> [ProviderServerTool] {
        ["datetime", "image_generation", "shell", "apply_patch", "files", "advisor", "subagent"].map {
            ProviderServerTool(type: "openrouter:" + $0, parameters: .object([:]))
        }
    }
    /// Only for AskWebSearch's own request, whose whole input is one checked query.
    static func web(model: String) -> [ProviderServerTool] {
        ["web_search", "web_fetch"].map {
            ProviderServerTool(type: "openrouter:" + $0, parameters: $0 == "web_search" && model.hasPrefix("x-ai/") ? .object(["x_search": .object([:])]) : .object([:]))
        }
    }
    static func includesWeb(_ tools: [ProviderServerTool]) -> Bool { tools.contains { $0.type == "openrouter:web_search" } }
}
