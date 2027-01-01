import CoreSpotlight
import Foundation
import GRDB

/// One process-wide database and a relocatable audio tree. Tests inject a temporary root.
final class RecapStorage {
    enum StorageError: Error {
        case testHost, outsideRoot
        case backupExclusionRepairFailed(URL, expected: Bool, actual: Bool?)
    }
    /// The process's storage. Only a working one is kept (audit P25-1): a background launch before the first unlock
    /// after a restart cannot open the database or read the Keychain yet, and that failure must not last the whole
    /// run. A failure is retried on a later use (see `SuccessCache`) or at once after `retryAfterFailure()`.
    static var shared: Result<RecapStorage, Error> { sharedCache.result }
    /// Protected data became available (or another known recovery): the next use opens again.
    static func retryAfterFailure() { sharedCache.allowRetry() }
    // Hosted tests must never open the real app container.
    private static let sharedCache = SuccessCache<RecapStorage> {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            throw StorageError.testHost
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        let root = support.appendingPathComponent("Recap", isDirectory: true)
        let fresh = isAbsent(root) && isAbsent(AccountLocalEraser.defaultMarkerURL())
        // An account erase that was killed part-way finishes here, before anything opens the database.
        try AccountLocalEraser.resumePendingErase(directories: [root, FileManager.default.temporaryDirectory], resetPreferences: {
            if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
            // The deleted account's titles and names must not stay in Spotlight (Audit 2 #18).
            CSSearchableIndex.default().deleteAllSearchableItems(completionHandler: nil)
        })
        if AccountConfiguration.enabled {
            let saved = try AccountSessionStore().read()
            let pending = root.appendingPathComponent("archive/restore/pending")
            let account = try? JSONDecoder().decode(ArchiveRestoreCutover.Marker.self, from: Data(contentsOf: pending)).accountID
            // Signing out after staging must leave recording/sign-in available. The staged
            // copy waits for its own account instead of blocking the storage open.
            if account == nil || account == saved?.accountID {
                try ArchiveRestoreCutover.apply(root: root, session: saved)
            }
        }
        return try RecapStorage(root: root, markNewcomer: fresh)
    }
    let root: URL
    let database: RecapDatabase
    let historicalSegmentCeiling: Int64
    private let launchCreationSequence: UInt64
    private var discoveredHistory = false
    private let listAudioFiles: (URL) throws -> [URL]
    private let registerAudioFile: (TranscriptRepository, URL) throws -> Void
    var audioDirectory: URL { root.appendingPathComponent("audio", isDirectory: true) }
    var liveDirectory: URL { audioDirectory.appendingPathComponent("live", isDirectory: true) }
    var ringDirectory: URL { audioDirectory.appendingPathComponent("ring", isDirectory: true) }
    var importDirectory: URL { audioDirectory.appendingPathComponent("import", isDirectory: true) }
    var externalDirectory: URL { audioDirectory.appendingPathComponent("external", isDirectory: true) }
    // Local-only and outside audio: a restored library should never inherit admission.
    private static func newcomerMarker(_ root: URL) -> URL { root.appendingPathComponent(".install/newcomer") }
    static func hasNewcomerMarker(_ root: URL) -> Bool { (try? newcomerMarker(root).checkResourceIsReachable()) == true }
    static func isAbsent(_ url: URL) -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); return false }
        catch { return [CocoaError.Code.fileNoSuchFile, .fileReadNoSuchFile].contains((error as? CocoaError)?.code ?? .fileReadUnknown) }
    }
    init(root: URL, listAudioFiles: @escaping (URL) throws -> [URL] = RecapStorage.audioFiles,
         onStatement: ((String) -> Void)? = nil,
         registerAudioFile: @escaping (TranscriptRepository, URL) throws -> Void = { try $0.register(url: $1) },
         temporaryDirectory: URL = FileManager.default.temporaryDirectory, markNewcomer: Bool = false) throws {
        self.listAudioFiles = listAudioFiles; self.registerAudioFile = registerAudioFile
        launchCreationSequence = CaptureStore.currentCreationSequence
        let root = root.standardizedFileURL
        self.root = root
        let fresh = markNewcomer && Self.isAbsent(root)
        for var directory in [root, root.appendingPathComponent("audio", isDirectory: true)] + ["live", "ring", "import", "external"].map({ root.appendingPathComponent("audio/" + $0, isDirectory: true) }) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
            // R169: include the database at the root, but keep all audio out of device backup.
            let excluded = directory != root
            // Always repair rather than deciding from a potentially stale resource-value read.
            var values = URLResourceValues(); values.isExcludedFromBackup = excluded
            try directory.setResourceValues(values)
            var verificationURL = URL(fileURLWithPath: directory.path, isDirectory: true)
            verificationURL.removeAllCachedResourceValues()
            let actual = try verificationURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            guard actual == excluded else {
                throw StorageError.backupExclusionRepairFailed(directory, expected: excluded, actual: actual)
            }
        }
        let databasePath = self.root.appendingPathComponent("recap.sqlite").path
        database = try RecapDatabase(path: databasePath, onStatement: onStatement)
        BackgroundRetryDiagnostics.databasePath = databasePath
        historicalSegmentCeiling = try database.queue.read { try Int64.fetchOne($0, sql: "SELECT COALESCE(MAX(id),0) FROM segment")! }
        if fresh { try? ArchiveFiles.write(Data(), to: Self.newcomerMarker(root)) }
        // P10 (decision 9): a forget killed between its commit and its cleanup left the marker.
        ProcessingForget.finishInterrupted(root: root, database: database, temporaryDirectory: temporaryDirectory)
        HostedSummaryOutbox.finishInterrupted(in: root)
        _ = HostedSummaryOutbox.scrubRecaps(in: root, database: database)
        // F3: made files whose item is gone, stale names and .tmp leftovers, and the share copies (launch only).
        MadeSweep.sweep(root: root, temporaryDirectory: temporaryDirectory, database: database)
    }
    static func audioFiles(_ directory: URL) throws -> [URL] {
        var listingError: Error?
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [], options: [], errorHandler: { _, error in
            listingError = error; return false
        }) else { return [] }
        let urls = files.allObjects.compactMap { $0 as? URL }
        if let listingError { throw listingError }
        return urls
    }
    func isCurrentLaunchFile(_ url: URL) -> Bool { CaptureStore.wasCreated(url, after: launchCreationSequence) }
    func registerAudioFiles(in repository: TranscriptRepository) throws {
        try repository.prepareForCatchUp()
        let files: [URL]
        if discoveredHistory { files = CaptureStore.filesCreated(after: launchCreationSequence, under: audioDirectory) }
        else { files = try listAudioFiles(audioDirectory) }
        var firstError: Error?
        for url in files where url.pathExtension == "opuslog" {
            do {
                do {
                    // Registration caches successes before this probe, so known/sealed files
                    // require no per-file stat, database lookup, or header open on idle runs.
                    if repository.isRegisteredThisProcess(url) { continue }
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    // A newly created writer may not have emitted its 19-byte header yet.
                    if isCurrentLaunchFile(url), (values.fileSize ?? 0) < 19 { continue }
                    if values.isRegularFile == true { try registerAudioFile(repository, url) }
                } catch let error where error is CaptureStoreError || error is CocoaError || error is POSIXError {
                    try repository.recordSkip(url: url, reason: "Unreadable capture file: " + error.localizedDescription)
                    // A historical file cannot be an in-progress header write. Avoid
                    // retrying known immutable garbage on every idle run this launch.
                    if !isCurrentLaunchFile(url) { repository.ignoreHistoricalFile(url) }
                }
            } catch {
                // A failed registration (or skip record) must not hide later files.
                repository.noteRegistrationFailed(url: url)
                if firstError == nil { firstError = error }
            }
        }
        // The listing ran to its end, so earlier launches' files are known (or held as failed).
        repository.firstListingFinished()
        if let firstError { throw firstError }
        discoveredHistory = true
    }
}
