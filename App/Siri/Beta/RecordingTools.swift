#if RECAP_SIRI_AI
import AppIntents

@available(iOS 27.3, *)
extension PauseRecordingIntent: ToolIntent {}

@available(iOS 27.3, *)
extension ResumeRecordingIntent: ToolIntent {}
#endif
