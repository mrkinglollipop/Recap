#if RECAP_SIRI_AI
import AppIntents

// Sending follow-ups to Reminders by voice. It asks first (`requestConfirmation`) and records the
// hand-off as the app does, so Siri reaches it only through this tool, never through Siri's own Reminders.

@available(iOS 27.3, *)
extension HandOffFollowUpsIntent: ToolIntent {}
#endif
