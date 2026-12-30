import Foundation
import GRDB

/// A restore can replace the job journal before its handoffs reach the server. Carry only
/// cancellation IDs to the new database. Those IDs must never reopen an old local attempt.
enum ServerFirstRecapCancellation {
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE server_first_recap_cancellation (
                id TEXT PRIMARY KEY NOT NULL,
                account_id TEXT NOT NULL,
                expires_at INTEGER NOT NULL
            )
            """)
    }

    static func copy(from previous: Database, to restored: Database, account: String, now: Int64) throws {
        if try previous.tableExists("server_first_recap_batch") {
            let pending = try Row.fetchAll(previous, sql: """
                SELECT id,expires_at FROM server_first_recap_batch WHERE account_id=? AND saved=0
                """, arguments: [account])
            for row in pending {
                let expiry: Int64 = row["expires_at"]
                // Batch creation might have started just before the upload deadline.
                if expiry + 3 * 86_400_000 > now {
                    try insert(restored, id: row["id"], account: account, expires: expiry + 3 * 86_400_000)
                }
            }
        }
        if try previous.tableExists("server_first_recap_cancellation") {
            let pending = try Row.fetchAll(previous, sql: """
                SELECT id,expires_at FROM server_first_recap_cancellation WHERE account_id=? AND expires_at>?
                """, arguments: [account, now])
            for row in pending {
                try insert(restored, id: row["id"], account: account, expires: row["expires_at"])
            }
        }
        guard try previous.tableExists("server_first_recap_handoff"), try previous.columns(in: "server_first_recap_handoff").contains(where: { $0.name == "expires_at" }) else { return }
        let recordsProviderRefusals = try previous.columns(in: "job_attempt").contains { $0.name == "server_refused" }
        for entry in try ServerFirstRecapHandoff.all(previous) where entry.accountID == account {
            guard let expires = try Int64.fetchOne(previous, sql: "SELECT expires_at FROM server_first_recap_handoff WHERE id=?",
                                                  arguments: [entry.id.uuidString]), expires > now else { continue }
            // A locally saved recap already owns this result. Only cancel work still open on the old phone.
            if try entry.disposition(previous, accountID: account, recordsProviderRefusals: recordsProviderRefusals) != .acknowledge {
                try insert(restored, id: entry.id.uuidString, account: account, expires: expires)
            }
        }
    }

    private static func insert(_ db: Database, id: String, account: String, expires: Int64) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO server_first_recap_cancellation(id,account_id,expires_at) VALUES(?,?,?)",
                       arguments: [id, account, expires])
    }

    static func pending(_ db: Database, account: String, now: Int64) throws -> [UUID] {
        try String.fetchAll(db, sql: "SELECT id FROM server_first_recap_cancellation WHERE account_id=? AND expires_at>? ORDER BY id",
                           arguments: [account, now]).compactMap(UUID.init(uuidString:))
    }

    static func remove(_ db: Database, id: UUID, account: String) throws {
        try db.execute(sql: "DELETE FROM server_first_recap_cancellation WHERE id=? AND account_id=?", arguments: [id.uuidString, account])
    }

    static func expire(_ db: Database, now: Int64) throws {
        try db.execute(sql: "DELETE FROM server_first_recap_cancellation WHERE expires_at<=?", arguments: [now])
    }
}
