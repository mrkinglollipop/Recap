import Foundation
import GRDB

/// The rendered files of made items (ask-and-files.md, flow 4). A file's name says what it was built from:
/// `made/<uid>/<format>-<hash16>-r<renderer version>.<ext>`. A file exists and its name matches, or it is
/// rebuilt; a file left by a rename, a renderer bump or a kill can never be handed out stale. There is no
/// table of rendered files and no network use.

/// Injected platform rendering. OOXML, sheet CSV and Mermaid text remain pure functions called directly.
struct MadeRenderers {
    var document: any MadeDocumentRendering = PlatformDocumentRenderer()
    var chart: (_ title: String, _ spec: ChartSpec, _ format: MadeFormat) async throws -> Data
    var diagram: (_ title: String, _ spec: DiagramSpec, _ format: MadeFormat) async throws -> Data
    #if os(iOS)
    @MainActor static func live(mermaid: MermaidRenderer? = nil) -> MadeRenderers {
        let mermaid = mermaid ?? MermaidRenderer()
        return MadeRenderers(
            chart: { title, spec, format in try await ChartRender.render(title: title, spec: spec, format: format) },
            diagram: { _, spec, format in try await mermaid.render(spec.text, format: format) })
    }
    #endif
}

typealias MadeFileWriter = (_ data: Data, _ url: URL) throws -> Void


actor MadeFiles {
    enum Step { case rendered, tempWritten, renamed }

    private struct Key: Hashable { let uid: String; let format: MadeFormat }

    nonisolated let root: URL
    nonisolated let temporaryDirectory: URL
    private let database: RecapDatabase
    private let store: AskStore
    private let renderers: MadeRenderers
    private let labeler: SourceLabeler
    private let versions: MadeRendererVersions
    private let writer: MadeFileWriter
    private let hook: (Step) async -> Void
    private var inFlight: [Key: Task<URL, Error>] = [:]

    init(root: URL, temporaryDirectory: URL = FileManager.default.temporaryDirectory, database: RecapDatabase,
         renderers: MadeRenderers, labeler: SourceLabeler? = nil, versions: MadeRendererVersions = .current,
         writer: @escaping MadeFileWriter = MadeFiles.defaultWriter, hook: @escaping (Step) async -> Void = { _ in }) {
        self.root = root.standardizedFileURL
        self.temporaryDirectory = temporaryDirectory
        self.database = database
        self.store = AskStore(database: database)
        self.renderers = renderers
        self.labeler = labeler ?? SourceLabeler(database: database)
        self.versions = versions; self.writer = writer; self.hook = hook
    }

    /// For F6: the storage's root and database, the default temporary directory, the live renderers.
    #if os(iOS)
    @MainActor init(storage: RecapStorage) {
        self.init(root: storage.root, database: storage.database, renderers: .live())
    }
    #endif

    /// `<format>-<hash16>-r<version>.<ext>`. The hash is SHA-256 over the title's UTF-8 byte count as a
    /// big-endian UInt64, the title's bytes, then the spec string's bytes exactly as stored (decision 2).
    static func fileName(title: String, spec: String, format: MadeFormat, version: Int) -> String {
        MadeNames.fileName(title: title, spec: spec, format: format, version: version)
    }

    static let defaultWriter: MadeFileWriter = { data, url in
        try data.write(to: url, options: [.completeFileProtectionUntilFirstUserAuthentication])
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    // MARK: - The file

    /// The rendered file for `format`, built first if it is missing (flow 4). One build per (uid, format) at
    /// a time: a second call for the same pair waits for the first one's result (decision 5).
    func file(uid: String, format: MadeFormat) async throws -> URL {
        let key = Key(uid: uid, format: format)
        if let running = inFlight[key] { return try await running.value }
        let task = Task<URL, Error> { try await self.fileNow(uid: uid, format: format) }
        inFlight[key] = task
        do {
            let url = try await task.value
            inFlight[key] = nil
            return url
        } catch {
            inFlight[key] = nil
            throw error
        }
    }

    private func readItem(_ uid: String) throws -> AskStore.MadeItem? { try store.madeItem(uid: uid) }

    private func fileNow(uid: String, format: MadeFormat) async throws -> URL {
        guard MadeNames.isSafeUID(uid) else { throw MadeFileError.notFound }
        let first: AskStore.MadeItem?
        do { first = try readItem(uid) } catch { throw MadeFileError.couldNotMake }
        guard var item = first else { throw MadeFileError.notFound }
        guard MadeFormat.formats(for: item.kind).contains(format) else { throw MadeFileError.formatNotOffered }

        let existing = fileName(for: item, format: format)
        switch ProcessingForget.pathSafety(base: root, components: ["made", uid, existing], checkLast: true) {
        case .unsafe: throw MadeFileError.couldNotMake
        case .missing: break
        case .safe:
            let url = root.appendingPathComponent("made/\(uid)/\(existing)")
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return url }
            throw MadeFileError.couldNotMake
        }

        var createdFolder = false
        do {
            for attempt in 1...2 {
                if let url = try await buildOnce(item, format: format, createdFolder: &createdFolder) { return url }
                // The title or spec changed during the build (decision 4): once more from the new values.
                guard attempt == 1, let again = try readItem(uid) else { break }
                item = again
            }
            throw MadeFileError.couldNotMake
        } catch {
            // A build that fails for any reason: if the item is gone, that is the answer (flow 4, decision 4).
            // The cleanup goes through the R133 helpers, so a path `prepareFolder` refused is never touched here.
            let gone = itemIsGone(uid)
            if createdFolder { removeCreatedFolder(uid: uid, onlyIfEmpty: !gone) }
            if gone { throw MadeFileError.notFound }
            throw (error as? MadeFileError) ?? MadeFileError.couldNotMake
        }
    }

    /// True only when the read succeeded and found no row: a failed read must never look like "gone".
    private func itemIsGone(_ uid: String) -> Bool {
        do { return try readItem(uid) == nil } catch { return false }
    }

    private func fileName(for item: AskStore.MadeItem, format: MadeFormat) -> String {
        if item.kind == .file { return item.filename }
        return Self.fileName(title: item.title, spec: item.spec, format: format, version: versions.version(item.kind, format))
    }

    /// One build. Returns nil when the item changed under it (its file is removed); throws otherwise.
    private func buildOnce(_ item: AskStore.MadeItem, format: MadeFormat, createdFolder: inout Bool) async throws -> URL? {
        let name = fileName(for: item, format: format)
        let data: Data
        if item.kind == .file { guard let bytes = item.content else { throw MadeFileError.badSpec }; data = bytes }
        else {
            let spec = try MadeSpec.decode(kind: item.kind, spec: item.spec, specVersion: item.specVersion)
            data = try await render(item, spec: spec, format: format)
        }
        await hook(.rendered)
        guard let before = try readItem(item.uid) else { throw MadeFileError.notFound }
        if fileName(for: before, format: format) != name { return nil }

        let folder = try prepareFolder(uid: item.uid, created: &createdFolder)
        let uid = item.uid, tempName = name + ".tmp"
        let temp = folder.appendingPathComponent(tempName), final = folder.appendingPathComponent(name)
        do { try writer(data, temp) } catch { removeEntry(uid: uid, name: tempName); throw MadeFileError.couldNotMake }
        await hook(.tempWritten)
        guard Darwin.rename(temp.path, final.path) == 0 else {
            removeEntry(uid: uid, name: tempName); throw MadeFileError.couldNotMake
        }
        do { try CaptureFileRewriter.syncDirectory(folder) } catch { removeEntry(uid: uid, name: name); throw MadeFileError.couldNotMake }
        await hook(.renamed)

        // Decision 4: a build cannot outlive its item. Removals here and in the caller's catch go through the
        // R133 helpers below; a removal that cannot be done safely fails the build rather than retrying.
        let after: AskStore.MadeItem?
        do { after = try readItem(uid) } catch {
            removeEntry(uid: uid, name: name)
            throw MadeFileError.couldNotMake
        }
        guard let after else {
            removeEntry(uid: uid, name: name)
            throw MadeFileError.notFound   // the caller's catch removes the folder if this call created it
        }
        if fileName(for: after, format: format) != name {
            guard removeEntry(uid: uid, name: name) else { throw MadeFileError.couldNotMake }
            return nil
        }
        removeOlderFiles(uid: uid, format: format, keeping: name)
        return final
    }

    /// Step 7: the other files of the same format. A failure here is not a failed build; the launch sweep is the backstop.
    private func removeOlderFiles(uid: String, format: MadeFormat, keeping name: String) {
        guard let entries = listEntries(uid: uid) else { return }
        for entry in entries where entry != name && entry.hasPrefix(format.rawValue + "-") { removeEntry(uid: uid, name: entry) }
    }

    // MARK: - R133 removals under made/<uid>/

    /// Removes `made/<uid>/<name>`. `made` and `made/<uid>` are checked from the root first, without following
    /// links; a final item that is itself a link is removed as a link. True when it is gone (removed or
    /// explicitly missing); false when the path is unsafe or the removal failed.
    @discardableResult
    private func removeEntry(uid: String, name: String) -> Bool {
        switch ProcessingForget.pathSafety(base: root, components: ["made", uid, name], checkLast: false) {
        case .missing: return true
        case .unsafe: return false
        case .safe: break
        }
        do { try FileManager.default.removeItem(at: root.appendingPathComponent("made/\(uid)/\(name)")); return true }
        catch where ProcessingForget.isMissing(error) { return true } catch { return false }
    }

    /// The entry names of `made/<uid>/`, or nil when it cannot be reached without crossing a link or cannot be listed.
    private func listEntries(uid: String) -> [String]? {
        switch ProcessingForget.pathSafety(base: root, components: ["made", uid], checkLast: true) {
        case .missing: return []
        case .unsafe: return nil
        case .safe: break
        }
        do { return try ProcessingForget.listDirectory(root.appendingPathComponent("made/\(uid)", isDirectory: true)).map(\.lastPathComponent) }
        catch where ProcessingForget.isMissing(error) { return [] } catch { return nil }
    }

    /// Removes the `made/<uid>/` folder this call created. With `onlyIfEmpty` a folder holding anything stays.
    /// Entries go one by one through `removeEntry`; the folder itself goes with `rmdir`, which never recurses, so
    /// nothing that appeared after the listing is removed. A folder that became a link is removed as a link.
    private func removeCreatedFolder(uid: String, onlyIfEmpty: Bool) {
        switch ProcessingForget.pathSafety(base: root, components: ["made", uid], checkLast: false) {
        case .safe: break
        case .missing, .unsafe: return
        }
        let folder = root.appendingPathComponent("made/\(uid)", isDirectory: true)
        if (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            try? FileManager.default.removeItem(at: folder); return
        }
        guard let entries = listEntries(uid: uid) else { return }
        if onlyIfEmpty && !entries.isEmpty { return }
        for name in entries where !removeEntry(uid: uid, name: name) { return }
        _ = Darwin.rmdir(folder.path)
    }

    private func render(_ item: AskStore.MadeItem, spec: MadeSpec, format: MadeFormat) async throws -> Data {
        let version = versions.version(item.kind, format)
        do {
            switch (spec, format) {
            case (.document(let document), .pdf):
                let labels = try labeler.labels(for: item.sources)
                return try renderers.document.render(title: item.title, spec: document, labels: labels, version: version)
            case (.document(let document), .docx):
                let labels = try labeler.labels(for: item.sources)
                return try OoxmlWord.render(title: item.title, spec: document, labels: labels, version: version)
            case (.sheet(let sheet), .xlsx):
                return try OoxmlExcel.render(title: item.title, spec: sheet, version: version)
            case (.sheet(let sheet), .csv):
                return SheetCSV.render(spec: sheet, version: version)
            case (.chart(let chart), .png), (.chart(let chart), .pdf):
                return try await renderers.chart(item.title, chart, format)
            case (.diagram(let diagram), .png), (.diagram(let diagram), .pdf):
                return try await renderers.diagram(item.title, diagram, format)
            case (.diagram(let diagram), .mmd):
                return Data(diagram.text.utf8)   // the lines joined with "\n": no BOM, no trailing newline
            default:
                throw MadeFileError.formatNotOffered
            }
        } catch let error as MadeFileError { throw error } catch { throw MadeFileError.couldNotMake }
    }

    // MARK: - Folders

    private func prepareFolder(uid: String, created: inout Bool) throws -> URL {
        switch ProcessingForget.pathSafety(base: root, components: ["made"], checkLast: true) {
        case .unsafe: throw MadeFileError.couldNotMake
        case .missing: try makeDirectory(root.appendingPathComponent("made", isDirectory: true))
        case .safe: break
        }
        let folder = root.appendingPathComponent("made/\(uid)", isDirectory: true)
        switch ProcessingForget.pathSafety(base: root, components: ["made", uid], checkLast: true) {
        case .unsafe: throw MadeFileError.couldNotMake
        case .missing: try makeDirectory(folder); created = true
        case .safe: break
        }
        return folder
    }

    /// As `RecapStorage.init` makes its folders: the same protection class, kept out of device backup.
    private func makeDirectory(_ url: URL) throws {
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: protection)
            try FileManager.default.setAttributes(protection, ofItemAtPath: url.path)
            var directory = url
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        } catch { throw MadeFileError.couldNotMake }
    }
}
