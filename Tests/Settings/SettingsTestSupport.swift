import Foundation
import GRDB
@testable import Recap

extension AccountSettings {
    /// Retain fixture names for diagnostics while using a private SQLite database, never defaults.
    convenience init?(suiteName: String) {
        try? self.init(database: RecapDatabase(path: ":memory:"))
    }
    func removePersistentDomain(forName: String) {
        for key in dictionaryRepresentation().keys { removeObject(forKey: key) }
    }
    func dictionaryRepresentation() -> [String: Any] {
        // Tests inspect the same public serialization path as consumers.
        // Only fixture keys are enumerated here; this seam has no production persistence role.
        var result: [String: Any] = [:]
        for key in storedKeys { result[key] = object(forKey: key) }
        return result
    }
}
