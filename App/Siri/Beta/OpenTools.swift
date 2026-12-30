#if RECAP_SIRI_AI
import AppIntents

// On 27.3 an app with any tool intent loses its App Shortcuts in Siri, so every intent that
// Siri should reach by voice is a tool: finding conversations and opening each page.

@available(iOS 27.3, *)
extension FindConversationsIntent: ToolIntent {}

@available(iOS 27.3, *)
extension OpenConversationIntent: ToolIntent {}

@available(iOS 27.3, *)
extension OpenPersonIntent: ToolIntent {}

@available(iOS 27.3, *)
extension OpenTopicIntent: ToolIntent {}

@available(iOS 27.3, *)
extension OpenDayIntent: ToolIntent {}
#endif
