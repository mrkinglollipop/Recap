import Foundation
import GRDB

/// The purge executor and the launch sweep for made files (ask-and-files.md, flow 4 step 4 and flow 3).
///
/// Every removal follows R133: nothing is listed or removed through a symbolic link at or below a base
/// folder, a link that is itself an entry is removed as a link, and only an explicit no-such-file error counts
/// as gone. The sweep decides by file name only and never reads a file date (F3 decision 6). Both entry points
/// are static, never throw, and return true when nothing failed.
enum MadeSweep {
    /// Step 1 only: the `made_purge` rows. Safe to call while the app runs: it touches no `.tmp` file and no
    /// share copy that has no row. F4 calls it after a forget commits and F6 after an owner Delete.
    /// A rowed folder that holds a `.tmp` may have a build still writing in it (the build notices the item is
    /// gone and cleans up after itself), so that folder is deferred untouched: its row stays and the result is
    /// false. Launch removes abandoned `.tmp` files first and then purges again.
    @discardableResult
    static func purge(root: URL, temporaryDirectory: URL, database: RecapDatabase,
                      versions: MadeRendererVersions = .current) -> Bool {
        let paths: [String]
        do { paths = try database.queue.read { try String.fetchAll($0, sql: "SELECT path FROM made_purge ORDER BY requested_at,path") } }
        catch { return false }
        let store = AskStore(database: database)
        var ok = true
        for path in paths {
            guard let (base, components) = target(of: path, root: root, temporaryDirectory: temporaryDirectory) else { ok = false; continue }
            switch removeFolder(base: base, components: components) {
            case .gone:
                if (try? store.clearPurge(path: path)) == nil { ok = false }
            case .failed: ok = false
            }
        }
        return ok
    }

    /// Launch only, before anything builds: `made/` against the items, everything in `tmp/made-share/`, then
    /// `purge`. At launch no build is running, so every `.tmp` is abandoned: the first two steps remove them
    /// (a purged item has no row, so its whole folder goes), and the purge that follows finds nothing deferred.
    @discardableResult
    static func sweep(root: URL, temporaryDirectory: URL, database: RecapDatabase,
                      versions: MadeRendererVersions = .current) -> Bool {
        var ok = sweepMade(root: root, database: database, versions: versions)
        if !sweepShares(temporaryDirectory: temporaryDirectory) { ok = false }
        if !purge(root: root, temporaryDirectory: temporaryDirectory, database: database, versions: versions) { ok = false }
        return ok
    }

    // MARK: - Purge rows

    /// `made/<uid>/` below the root or `tmp/made-share/<uid>/` below the temporary directory (with `tmp/`
    /// dropped), and nothing else. Any other path is refused.
    private static func target(of path: String, root: URL, temporaryDirectory: URL) -> (base: URL, components: [String])? {
        if path.hasPrefix("made/"), path.hasSuffix("/") {
            let uid = String(path.dropFirst("made/".count).dropLast())
            if MadeNames.isSafeUID(uid) { return (root, ["made", uid]) }
        }
        if path.hasPrefix("tmp/made-share/"), path.hasSuffix("/") {
            let uid = String(path.dropFirst("tmp/made-share/".count).dropLast())
            if MadeNames.isSafeUID(uid) { return (temporaryDirectory, ["made-share", uid]) }
        }
        return nil
    }

    private enum Removal { case gone, failed }

    /// Removes the folder `components` below `base`. A folder that is itself a link is removed as a link. A folder
    /// holding a `.tmp` is deferred untouched. Entries go one by one; the folder itself goes with `rmdir`, which
    /// never recurses, so a `.tmp` written after the listing makes the removal fail instead of being deleted.
    private static func removeFolder(base: URL, components: [String]) -> Removal {
        switch ProcessingForget.pathSafety(base: base, components: components, checkLast: false) {
        case .missing: return .gone
        case .unsafe: return .failed
        case .safe: break
        }
        let folder = components.reduce(base) { $0.appendingPathComponent($1) }
        let values: URLResourceValues
        do { values = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) }
        catch where ProcessingForget.isMissing(error) { return .gone } catch { return .failed }
        if values.isSymbolicLink == true || values.isDirectory != true { return remove(folder) ? .gone : .failed }
        // List through the injectable listing, so an enumeration error keeps the row.
        let entries: [URL]
        do { entries = try ProcessingForget.listDirectory(folder) } catch where ProcessingForget.isMissing(error) { return .gone } catch { return .failed }
        if entries.contains(where: { $0.lastPathComponent.hasSuffix(".tmp") }) { return .failed }
        var allGone = true
        for entry in entries where !remove(entry) { allGone = false }
        guard allGone else { return .failed }
        if Darwin.rmdir(folder.path) == 0 || errno == ENOENT { return .gone }
        return .failed
    }

    /// True when the item is gone: removed, or explicitly missing. `removeItem` removes a link as a link.
    @discardableResult
    private static func remove(_ url: URL) -> Bool {
        do { try FileManager.default.removeItem(at: url); return true } catch where ProcessingForget.isMissing(error) { return true } catch { return false }
    }

    // MARK: - made/

    private static func sweepMade(root: URL, database: RecapDatabase, versions: MadeRendererVersions) -> Bool {
        // A failed read must never look like "no rows": delete nothing then.
        let rows: [Row]
        do { rows = try database.queue.read { try Row.fetchAll($0, sql: "SELECT uid,kind,title,spec,filename FROM made_item") } }
        catch { return false }
        switch ProcessingForget.pathSafety(base: root, components: ["made"], checkLast: true) {
        case .missing: return true
        case .unsafe: return false
        case .safe: break
        }
        var expected: [String: Set<String>] = [:]
        for row in rows {
            let uid: String = row["uid"]
            guard MadeNames.isSafeUID(uid) else { continue }
            let kind = AskStore.MadeKind(rawValue: row["kind"])
            if kind == .file { expected[uid] = [row["filename"] as String]; continue }
            expected[uid] = kind.map { MadeNames.expectedNames(kind: $0, title: row["title"], spec: row["spec"], versions: versions) } ?? []
        }
        let retained: Set<String>
        do {
            retained = try database.queue.read { db in
                Set(try String.fetchAll(db, sql: "SELECT json_extract(target,'$.fileUID') FROM ask_action WHERE kind IN ('save_file','rename_file','delete_file') AND state='added' AND json_valid(target) AND json_extract(target,'$.undoUntil')>? AND json_extract(target,'$.fileUID') IS NOT NULL", arguments: [Int64(Date().timeIntervalSince1970 * 1000)]))
            }
        } catch { return false }
        let made = root.appendingPathComponent("made", isDirectory: true)
        let entries: [URL]
        do { entries = try ProcessingForget.listDirectory(made) } catch where ProcessingForget.isMissing(error) { return true } catch { return false }
        var ok = true
        for entry in entries {
            let name = entry.lastPathComponent
            guard MadeNames.isSafeUID(name), let names = expected[name], isRealDirectory(entry) else {
                if !remove(entry) { ok = false }
                continue
            }
            // A kept folder: delete every entry that is not one of the item's current names.
            guard ProcessingForget.pathSafety(base: root, components: ["made", name], checkLast: true) == .safe else { ok = false; continue }
            let inside: [URL]
            do { inside = try ProcessingForget.listDirectory(entry) } catch where ProcessingForget.isMissing(error) { continue } catch { ok = false; continue }
            for file in inside where !retained.contains(name) && !(names.contains(file.lastPathComponent) && isRegularFile(file)) {
                if !remove(file) { ok = false }
            }
        }
        return ok
    }

    // MARK: - tmp/made-share/

    private static func sweepShares(temporaryDirectory: URL) -> Bool {
        switch ProcessingForget.pathSafety(base: temporaryDirectory, components: ["made-share"], checkLast: true) {
        case .missing: return true
        case .unsafe: return false
        case .safe: break
        }
        let folder = temporaryDirectory.appendingPathComponent("made-share", isDirectory: true)
        let entries: [URL]
        do { entries = try ProcessingForget.listDirectory(folder) } catch where ProcessingForget.isMissing(error) { return true } catch { return false }
        var ok = true
        for entry in entries where !remove(entry) { ok = false }
        return ok
    }

    // MARK: - Kinds (lstat semantics: a link is never a directory or a regular file here)

    private static func isRealDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) else { return false }
        return values.isSymbolicLink != true && values.isDirectory == true
    }
    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]) else { return false }
        return values.isSymbolicLink != true && values.isRegularFile == true
    }
}
