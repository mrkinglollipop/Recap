import GRDB

/// Matching runs only on the phone. Encrypted backups keep voiceprints so Restore preserves recognition. A plain
/// unencrypted copy (Share Data) keeps who spoke and the names and tags on each line, but no voiceprints or voice
/// recordings. Turn embeddings and all voice samples (embeddings and enrollment audio) are removed, and the copy is
/// vacuumed so the bytes leave its pages.
enum VoicePrivacy {
    static func strip(_ writer: some DatabaseWriter) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET embedding=NULL WHERE embedding IS NOT NULL")
            try db.execute(sql: "DELETE FROM voice_sample")
            // PPH1: people's photos are private too; a shared copy carries none.
            if try db.tableExists("person_photo") { try db.execute(sql: "DELETE FROM person_photo") }
            // Undo receipts (Ask's person delete and voice actions, Claude edits, the owner journal) keep
            // byte-exact copies of voice rows. The copy has no use for Undo, so those receipts are emptied.
            let voice = "(instr(%@,'voice_sample')>0 OR instr(%@,'person_photo')>0 OR instr(%@,'speaker_turn')>0 OR instr(%@,'embedding')>0 OR instr(%@,'audio_pcm')>0)"
            func carriesVoice(_ column: String) -> String { voice.replacingOccurrences(of: "%@", with: column) }
            try db.execute(sql: "UPDATE ask_action SET target='' WHERE \(carriesVoice("target"))")
            try db.execute(sql: "UPDATE claude_feed_application SET undo_json=NULL WHERE undo_json IS NOT NULL AND \(carriesVoice("undo_json"))")
            try db.execute(sql: "UPDATE owner_action SET payload='{}' WHERE \(carriesVoice("payload"))")
        }
        try writer.writeWithoutTransaction { try $0.execute(sql: "VACUUM") }
    }

    /// True when a copy holds no voiceprint or voice recording.
    static func isStripped(_ db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: """
            SELECT (SELECT COUNT(*) FROM speaker_turn WHERE embedding IS NOT NULL)+(SELECT COUNT(*) FROM voice_sample)
              +(SELECT COUNT(*) FROM ask_action WHERE instr(target,'voice_sample')>0 OR instr(target,'speaker_turn')>0)
            """) == 0
    }
}
