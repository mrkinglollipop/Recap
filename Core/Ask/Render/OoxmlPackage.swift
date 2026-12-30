import Foundation
import ZIPFoundation

enum OoxmlPackage {
    /// Ordered, in-memory deflate entries; UTC 1980 midnight becomes the same DOS fields in every zone.
    static func zip(_ parts: [(name: String, data: Data)]) throws -> Data {
        guard parts.first?.name == "[Content_Types].xml",
              Set(parts.map(\.name)).count == parts.count,
              parts.allSatisfy({ !$0.name.isEmpty && !$0.name.hasPrefix("/") && !$0.name.hasSuffix("/") && !$0.name.split(separator: "/").contains("..") }) else {
            throw MadeFileError.couldNotMake
        }
        do {
            let archive = try Archive(accessMode: .create)
            // ZIPFoundation 0.9.20 uses gmtime, so the calendar must be Gregorian UTC.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let fixed = calendar.date(from: DateComponents(year: 1980, month: 1, day: 1)) else {
                throw MadeFileError.couldNotMake
            }
            for part in parts {
                try archive.addEntry(with: part.name, type: .file, uncompressedSize: Int64(part.data.count),
                                     modificationDate: fixed, compressionMethod: .deflate) { position, size in
                    part.data.subdata(in: Int(position)..<(Int(position) + size))
                }
            }
            guard let data = archive.data else { throw MadeFileError.couldNotMake }
            return data
        } catch { throw MadeFileError.couldNotMake }
    }
}
