import GRDB

/// SQL shared by the People list, person page and summary's linked names. Speaker turns
/// belong to their import, or to the overlapping pendant conversation, never both lanes.
enum PersonConversationLinks {
    /// Pendant turns are found through the time index: a turn that ends after the conversation starts
    /// began no earlier than that start minus the longest turn, so the lower bound drops nothing.
    /// Without it, every person × conversation check walked all of that person's turns.
    static func voice(conversation c: String = "c", person: String = "p.id") -> String {
        """
        ((\(c).import_id IS NOT NULL AND EXISTS(SELECT 1 FROM segment seg JOIN speaker_turn st ON st.segment_id=seg.id
            WHERE seg.import_id=\(c).import_id AND st.person_id=\(person) AND st.suppressed_profile_id IS NULL))
          OR (\(c).import_id IS NULL AND EXISTS(SELECT 1 FROM speaker_turn st INDEXED BY speaker_turn_span JOIN segment seg ON seg.id=st.segment_id
            WHERE st.start_time>=\(c).start_time-(SELECT COALESCE(MAX(lt.end_time-lt.start_time),0) FROM speaker_turn lt)
              AND st.start_time<COALESCE((SELECT MIN(nc.start_time) FROM conversation nc
                WHERE nc.import_id IS NULL AND nc.state!='merged' AND nc.start_time>\(c).start_time
                  AND nc.start_time<=\(c).end_time),\(c).end_time+1)
              AND st.end_time>\(c).start_time AND st.person_id=\(person) AND st.suppressed_profile_id IS NULL AND seg.import_id IS NULL)))
        """
    }
    static func any(conversation c: String = "c", person: String = "p.id") -> String {
        "(EXISTS(SELECT 1 FROM conversation_person cp WHERE cp.conversation_id=\(c).id AND cp.person_id=\(person)) OR \(voice(conversation: c, person: person)))"
    }

    /// IPL1: an item the owner or Claude sets to name a person links that person to the item's recap, so the person's
    /// page lists it. The link is the item's (`owner_added=0`, like an extraction's): the item is the owner's record,
    /// and a Redo links the people its held items name again. Moving the item off `old`, or dropping it (`new` nil),
    /// removes old's link only when it is an item's (`owner_added=0`) and no other item in the recap still shown
    /// names old, as a Redo would. A voice needs no stored row (PPL4: it follows the speaker turns), and a person the
    /// owner or Claude added to the recap itself (`owner_added=1`) always stays.
    static func itemPersonChanged(_ db: Database, conversation: Int64, from old: Int64?, to new: Int64?, run: Int64) throws {
        if let new {
            try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) SELECT ?,id,? FROM person WHERE id=?",
                           arguments: [conversation, run, new])
        }
        guard let old, old != new else { return }
        try db.execute(sql: """
            DELETE FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=0
              AND NOT EXISTS(SELECT 1 FROM item WHERE conversation_id=? AND person_id=? AND owner_state!='dropped')
            """, arguments: [conversation, old, conversation, old])
    }
}
