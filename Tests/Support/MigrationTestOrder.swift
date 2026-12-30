import GRDB
import XCTest
@testable import Recap

/// The expected migration sequence for integration tests, read from the real migrator rather
/// than copied into each fixture. New migrations therefore extend every order assertion together.
enum MigrationTestOrder {
    static func all() throws -> [String] {
        let database = try RecapDatabase(path: ":memory:")
        defer { try? database.queue.close() }
        return try database.queue.read {
            try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
    }

    static func from(_ identifier: String) throws -> ArraySlice<String> {
        let migrations = try all()
        let index = try migrations.firstIndex(of: identifier).unwrapped("Unknown migration: \(identifier)")
        return migrations[index...]
    }

    /// Asserts that the newest migrations a database applied are exactly the real migrator's order
    /// from `identifier` to the end. The window is the expected list's own length, so a new
    /// migration extends the check instead of shifting a hard-coded count.
    static func assertTail(_ applied: [String], from identifier: String,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let expected = try Array(from(identifier))
        XCTAssertEqual(Array(applied.suffix(expected.count)), expected, file: file, line: line)
    }

    static func through(_ identifier: String) throws -> ArraySlice<String> {
        let migrations = try all()
        let index = try migrations.firstIndex(of: identifier).unwrapped("Unknown migration: \(identifier)")
        return migrations[...index]
    }
}

private extension Optional {
    func unwrapped(_ message: @autoclosure () -> String) throws -> Wrapped {
        guard let value = self else { throw MigrationOrderError.unknown(message()) }
        return value
    }
}

private enum MigrationOrderError: Error { case unknown(String) }
