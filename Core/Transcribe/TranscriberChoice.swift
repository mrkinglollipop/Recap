import Foundation

/// The owner's transcriber choice. Core owns the value so the draft transcriber builds for the Mac logic
/// lane; `TranscriberSettings.Choice` aliases it with the same raw values.
enum TranscriberChoice: String, CaseIterable { case parakeet, apple, cloud }
