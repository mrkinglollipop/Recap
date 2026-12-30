#if RECAP_SIRI_AI
import AppIntents

// Opening a screen is a tool too, so Siri can reach Unknown Voices and Settings by voice once any tool exists.

@available(iOS 27.3, *)
extension OpenRecapScreenIntent: ToolIntent {}
#endif
