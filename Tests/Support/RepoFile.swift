import Foundation

/// Locates checked-in files for tests both from a checkout and from Xcode Cloud's test bundle.
enum RepoFile {
    private static let sourceRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func url(_ relativePath: String) -> URL {
        if let found = existingURL(relativePath) { return found }
        fatalError("RepoFile could not find '\(relativePath)' in the source tree or the test bundle's RepoSnapshot")
    }

    /// The file's URL, or nil when neither the checkout nor the snapshot has it (an optional file).
    static func existingURL(_ relativePath: String) -> URL? {
        // Xcode Cloud's test machine has an empty /Volumes/workspace/repository, so the root folder
        // alone proves nothing: trust the source tree only when it holds a real checkout.
        let checkout = FileManager.default.fileExists(atPath: sourceRoot.appendingPathComponent("project.yml").path)
        let source = sourceRoot.appendingPathComponent(relativePath)
        if checkout, FileManager.default.fileExists(atPath: source.path) { return source }
        let snapshot = Bundle(for: RepoFileBundleToken.self).bundleURL
            .appendingPathComponent("RepoSnapshot").appendingPathComponent(relativePath)
        return FileManager.default.fileExists(atPath: snapshot.path) ? snapshot : nil
    }
}

private final class RepoFileBundleToken: NSObject {}
