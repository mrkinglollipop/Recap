import Foundation
import GRDB

enum ClaudeLedger {
    static func migrate(_ db: Database) throws {
        // Extend the existing run provider constraint without changing any row or reference.
        // GRDB's deferred FK check keeps references intact through the standard table rebuild.
        try AccountSettings.migrateLegacyProviderChoice(db)
        let objects = try String.fetchAll(db,sql:"SELECT sql FROM sqlite_master WHERE tbl_name='run' AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name")
        let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='run'")!
        let expanded = sql.replacingOccurrences(of: "CREATE TABLE run", with: "CREATE TABLE cla1_run")
            .replacingOccurrences(of: "'xai','openrouter','apple_fm'", with: "'xai','openrouter','anthropic','apple_fm'")
        try db.execute(sql: expanded)
        try db.execute(sql: "INSERT INTO cla1_run SELECT * FROM run; DROP TABLE run; ALTER TABLE cla1_run RENAME TO run")
        for object in objects { try db.execute(sql: object) }
        for table in ["job_attempt", "ask_attempt", "topic_summary_attempt"] {
            try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN account_id TEXT; ALTER TABLE \(table) ADD COLUMN paid_provider TEXT; ALTER TABLE \(table) ADD COLUMN paid_model TEXT; ALTER TABLE \(table) ADD COLUMN cache_write_tokens INTEGER")
        }
        try db.execute(sql: "ALTER TABLE topic_summary_attempt ADD COLUMN provider TEXT NOT NULL DEFAULT 'openrouter'; ALTER TABLE ask_attempt ADD COLUMN purpose TEXT NOT NULL DEFAULT 'ask'")
    }
    static func record(_ db: Database, table: String, id: Int64, usage: ProviderUsage) throws {
        precondition(["job_attempt", "ask_attempt", "topic_summary_attempt", "template_result_attempt"].contains(table))
        try db.execute(sql: "UPDATE \(table) SET account_id=?,paid_provider=?,paid_model=?,cache_write_tokens=? WHERE id=?",
            arguments: [usage.accountID, usage.paidProvider, usage.paidModel, usage.cacheWriteTokens, id])
    }
    /// Month spend per account for one vendor with an account list ("anthropic" or "openai").
    static func accounts(_ db: Database, start: Int64, end: Int64, provider: String = "anthropic") throws -> [String: Int64] {
        var result: [String: Int64] = [:]
        for table in ["job_attempt", "ask_attempt", "topic_summary_attempt", "template_result_attempt"] {
            for row in try Row.fetchAll(db, sql: "SELECT account_id,SUM(cost_microusd) AS cost FROM \(table) WHERE paid_provider=? AND started_at>=? AND started_at<? GROUP BY account_id", arguments: [provider, start, end]) {
                if let id: String = row["account_id"] { result[id, default: 0] += (row["cost"] as Int64?) ?? 0 }
            }
        }
        return result
    }
    /// One line of Recent Activity: how many Claude requests of one kind an account made in a time range.
    struct Usage: Equatable { let kind: String; let account: String?; let count: Int }
    /// Every request one vendor ("anthropic" or "openai") made in [start, end), grouped by what it was for and which account paid, busiest first.
    /// Recent Activity reads this so ordinary use shows up, not only switches and failures.
    static func usage(_ db: Database, start: Int64, end: Int64, provider: String = "anthropic") throws -> [Usage] {
        let sources: [(kind: String, sql: String)] = [
            ("Recaps", "SELECT account_id,COUNT(*) AS n FROM job_attempt WHERE paid_provider=? AND started_at>=? AND started_at<? GROUP BY account_id"),
            ("Ask", "SELECT account_id,COUNT(*) AS n FROM ask_attempt WHERE paid_provider=? AND purpose='ask' AND started_at>=? AND started_at<? GROUP BY account_id"),
            ("Topic summaries", "SELECT account_id,COUNT(*) AS n FROM topic_summary_attempt WHERE paid_provider=? AND started_at>=? AND started_at<? GROUP BY account_id"),
            ("Related links", "SELECT account_id,COUNT(*) AS n FROM ask_attempt WHERE paid_provider=? AND purpose='related' AND started_at>=? AND started_at<? GROUP BY account_id"),
            ("Profiles", "SELECT account_id,COUNT(*) AS n FROM ask_attempt WHERE paid_provider=? AND purpose='profile' AND started_at>=? AND started_at<? GROUP BY account_id"),
            ("Templates", "SELECT account_id,COUNT(*) AS n FROM template_result_attempt WHERE paid_provider=? AND started_at>=? AND started_at<? GROUP BY account_id"),
            ("Key checks", "SELECT account_id,COUNT(*) AS n FROM ask_attempt WHERE paid_provider=? AND purpose='key_test' AND started_at>=? AND started_at<? GROUP BY account_id"),
        ]
        var result: [Usage] = []
        for source in sources {
            for row in try Row.fetchAll(db, sql: source.sql, arguments: [provider, start, end]) {
                let count: Int = row["n"]
                if count > 0 { result.append(Usage(kind: source.kind, account: row["account_id"], count: count)) }
            }
        }
        return result
    }
    static func average(_ db: Database) throws -> ProviderUsage? {
        guard let row = try Row.fetchOne(db, sql: "SELECT AVG(input_tokens) AS input,AVG(output_tokens) AS output,AVG(COALESCE(cached_tokens,0)) AS cached,AVG(COALESCE(cache_write_tokens,0)) AS writes FROM (SELECT input_tokens,output_tokens,cached_tokens,cache_write_tokens FROM job_attempt WHERE outcome='ok' AND input_tokens IS NOT NULL AND output_tokens IS NOT NULL ORDER BY id DESC LIMIT 50)"),
              let input: Double = row["input"], let output: Double = row["output"] else { return nil }
        return .init(inputTokens: Int64(input.rounded()), cachedTokens: (row["cached"] as Double?).map { Int64($0.rounded()) }, outputTokens: Int64(output.rounded()), cacheWriteTokens: (row["writes"] as Double?).map { Int64($0.rounded()) })
    }
}
