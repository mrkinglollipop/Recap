import XCTest

/// Source checks (F3): rendering makes no network request and the sweep reads no file dates. If the simulator
/// cannot read the source tree these skip, and the report carries the `grep` result instead.
final class MadeSourceChecksTests: XCTestCase {
    private var repo: URL { RepoFile.url("") }

    private func texts(in directory: URL) throws -> [(String, String)] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }.sorted()
        return try names.map { ($0, try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)) }
    }

    func testRenderSourcesAndPageHoldNoNetworkWords() throws {
        let directory = repo.appendingPathComponent("Core/Ask/Render")
        guard let files = try? texts(in: directory), !files.isEmpty else { throw XCTSkip("source tree unreadable from the simulator") }
        XCTAssertGreaterThanOrEqual(files.count, 8)
        let namespaceNames = [
            "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties",
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument",
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering",
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet",
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles",
            "http://schemas.openxmlformats.org/package/2006/metadata/core-properties",
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
            "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
            "http://schemas.openxmlformats.org/package/2006/relationships",
            "http://schemas.openxmlformats.org/package/2006/content-types",
            "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
            "http://www.w3.org/2001/XMLSchema-instance",
            "http://purl.org/dc/elements/1.1/",
            "http://purl.org/dc/dcmitype/",
            "http://purl.org/dc/terms/",
        ]
        for (name, original) in files {
            var text = original
            if name == "OoxmlNames.swift" {
                for uri in namespaceNames { text = text.replacingOccurrences(of: uri, with: "") }
            } else {
                for uri in namespaceNames { XCTAssertFalse(text.contains(uri), "\(name) contains namespace URI") }
            }
            for word in ["URLSession", "http://", "https://", "NSURLConnection", "URLRequest"] {
                XCTAssertFalse(text.contains(word), "\(name) mentions \(word)")
            }
        }
        let page = try String(contentsOf: repo.appendingPathComponent("App/Resources/mermaid/render.html"), encoding: .utf8)
        for word in ["http://", "https://", "XMLHttpRequest", "fetch("] { XCTAssertFalse(page.contains(word), "render.html mentions \(word)") }
    }

    func testSweepReadsNoFileDates() throws {
        guard let text = try? String(contentsOf: repo.appendingPathComponent("Core/Ask/Render/MadeSweep.swift"), encoding: .utf8) else { throw XCTSkip("source tree unreadable") }
        for word in ["creationDate", "creationDateKey", "contentModificationDate", "contentModificationDateKey", ".modificationDate", "attributesOfItem"] {
            XCTAssertFalse(text.contains(word), "MadeSweep.swift mentions \(word)")
        }
    }

    func testRenderSourcesUseNoRequiredReasonAPIsBeyondTheManifest() throws {
        guard let files = try? texts(in: repo.appendingPathComponent("Core/Ask/Render")), !files.isEmpty else { throw XCTSkip("source tree unreadable") }
        for (name, text) in files {
            for word in ["systemUptime", "mach_absolute_time", "volumeAvailableCapacity", "volumeTotalCapacity", "systemFreeSize", "systemSize", "UserDefaults", "bootTime", "kern.boottime"] {
                XCTAssertFalse(text.contains(word), "\(name) mentions \(word)")
            }
        }
    }
}
