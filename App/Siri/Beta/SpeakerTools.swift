#if RECAP_SIRI_AI
import AppIntents

// Naming a speaker runs Ask's own speaker action and Undo (SiriEdit), on this iPhone only, and asks for
// Face ID when locked. No confirmation: it is reversible with "undo that".

@available(iOS 27.3, *)
extension NameSpeakerIntent: ToolIntent {}
#endif
