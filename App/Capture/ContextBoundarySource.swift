import Foundation

/// BNDS6: the device's contextual evidence for the conversation builder. Motion and place are
/// read only when the owner opted in (both default off; nothing here prompts); interaction comes
/// from DZ1/SPK1 and sound from BNDS4 windows over existing pendant PCM. Everything stays local.
extension ContextBoundary.Source {
    /// On in the app, off in the unit-test host (like `Settle.automatic`); tests pass a source.
    static var automatic: ContextBoundary.Source? {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? device() : nil
    }

    static func device(placeSince: @escaping () -> Int64? = { BoundaryPlaceSource.optedInSince() },
                       motion snapshot: BoundaryMotionSnapshot = .shared,
                       sound windows: BoundarySoundWindows = BoundarySoundWindows()) -> ContextBoundary.Source {
        ContextBoundary.Source(motion: { snapshot.events(from: $0, through: $1) },
                               places: { db, lo, hi in
                                   guard let since = placeSince(), try db.tableExists("boundary_place_observation") else { return [] }
                                   return try BoundaryPlaceEvidence.departures(db, from: lo, through: hi).filter { $0.time >= since }
                               },
                               interaction: { db, at in try BoundaryInteractionReader.read(db, at: at) },
                               sound: { db, root, at in try root.map { try windows.read(db, root: $0, candidate: at) } })
    }
}
