#if RECAP_SIRI_AI
import AppIntents

@available(iOS 27.3, *)
extension ReadDayRecapIntent: ToolIntent {}

@available(iOS 27.3, *)
extension FollowUpsIntent: ToolIntent {}

@available(iOS 27.3, *)
extension FollowUpsForDayIntent: ToolIntent {}
#endif
