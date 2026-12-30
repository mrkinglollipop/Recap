import Foundation

/// Owns only generated incoming directories. Originals outside this container are never moved or deleted.
final class ImportStaging {
    let container: URL
    let incoming: URL
    let inbox: URL
    private let files = FileManager.default
    private let now: () -> Date
    init(container: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true), now: @escaping () -> Date = Date.init) {
        self.container = container.resolvingSymlinksInPath().standardizedFileURL
        incoming = container.appendingPathComponent("tmp/incoming", isDirectory: true)
        inbox = container.appendingPathComponent("Documents/Inbox", isDirectory: true)
        self.now = now
    }
    private func inside(_ url: URL, _ root: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path.hasPrefix(root.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }
    func isInboxCopy(_ url: URL) -> Bool { inside(url, inbox) && inside(url, container) }
    func stage(_ source: URL) throws -> (url: URL, release: () -> Void) {
        guard source.isFileURL, inside(source, container), !inside(source, incoming),
              try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw OutsideImportError.unreadable }
        // Resolve before creating directories, and again afterwards: a symlink must never redirect staging outside home.
        guard inside(incoming, container) else { throw OutsideImportError.unreadable }
        try files.createDirectory(at: incoming, withIntermediateDirectories: true)
        guard inside(incoming, container) else { throw OutsideImportError.unreadable }
        let directory = incoming.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let release = { [self] in
            guard inside(directory, incoming), inside(directory, container) else { return }
            try? files.removeItem(at: directory)
        }
        do {
            var marked = directory
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try marked.setResourceValues(values)
            // Preserve only a media extension; never carry an owner's filename into our staging.
            let ext = source.pathExtension.lowercased()
            let safe = !ext.isEmpty && ext.count <= 16 && ext.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            let destination = directory.appendingPathComponent("recording" + (safe ? "." + ext : ""))
            try files.moveItem(at: source, to: destination)
            try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            return (destination, release)
        } catch { release(); throw OutsideImportError.unreadable }
    }
    func discardCopy(_ source: URL) {
        guard source.isFileURL, inside(source, container), !inside(source, incoming),
              let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return }
        try? files.removeItem(at: source)
    }
    /// Called once before accepting cold handoffs. Those URLs are protected even if their recording date is old.
    func sweep(preserving urls: [URL] = []) {
        for root in [incoming, inbox] where inside(root, container) {
            guard let children = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey]) else { continue }
            for child in children {
                guard inside(child, root), inside(child, container),
                      let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true,
                      !urls.contains(where: { $0.standardizedFileURL == child.standardizedFileURL || inside($0, child) }) else { continue }
                if root == incoming {
                    guard let modified = values.contentModificationDate, now().timeIntervalSince(modified) > 24 * 60 * 60 else { continue }
                }
                try? files.removeItem(at: child)
            }
        }
    }
}
