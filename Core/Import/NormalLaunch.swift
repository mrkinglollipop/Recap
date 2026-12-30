import Foundation

/// One decision for process startup and scene handling: does this launch run the normal app?
/// False only for a valid DEBUG `-RecapImportBench <minutes>` launch, which must open no owner data, start no capture and
/// handle no file hand-off. Release always returns true: the argument is not read.
enum NormalLaunch {
    /// A positive whole number of minutes, or nil.
    static func benchMinutes(_ argument: String?) -> Int? {
        #if DEBUG
        guard let argument, let minutes = Int(argument), minutes > 0 else { return nil }
        return minutes
        #else
        return nil
        #endif
    }
    static func allows(benchArgument: String?) -> Bool { benchMinutes(benchArgument) == nil }
    static var allowed: Bool {
        #if DEBUG
        return allows(benchArgument: UserDefaults.standard.string(forKey: "RecapImportBench"))
        #else
        return true
        #endif
    }
}
