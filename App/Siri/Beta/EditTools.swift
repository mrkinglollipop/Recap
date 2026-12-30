#if RECAP_SIRI_AI
import AppIntents

// Reversible writes. Each one runs Ask's own action and Undo (SiriEdit), asks for Face ID when
// locked, and the merge asks for confirmation first.

@available(iOS 27.3, *)
extension AddNoteIntent: ToolIntent {}

@available(iOS 27.3, *)
extension CreateFollowUpIntent: ToolIntent {}

@available(iOS 27.3, *)
extension DropFollowUpIntent: ToolIntent {}

@available(iOS 27.3, *)
extension RenamePersonIntent: ToolIntent {}

@available(iOS 27.3, *)
extension RenameTopicIntent: ToolIntent {}

@available(iOS 27.3, *)
extension MergePeopleIntent: ToolIntent {}

@available(iOS 27.3, *)
extension BookmarkIntent: ToolIntent {}

@available(iOS 27.3, *)
extension UndoLastChangeIntent: ToolIntent {}
#endif
