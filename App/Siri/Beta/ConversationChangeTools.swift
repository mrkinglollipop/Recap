#if RECAP_SIRI_AI
import AppIntents

// Redo, Combine and Separate (SIRI273-8). Each runs Ask's own action and keeps its card, asks for
// Face ID when locked, and always asks for confirmation first. Redo All is not a tool.

@available(iOS 27.3, *)
extension RedoRecapIntent: ToolIntent {}

@available(iOS 27.3, *)
extension CombineConversationsIntent: ToolIntent {}

@available(iOS 27.3, *)
extension SeparateConversationIntent: ToolIntent {}
#endif
