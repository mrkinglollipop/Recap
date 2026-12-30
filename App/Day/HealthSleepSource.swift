import Foundation
import HealthKit
import SwiftUI
import UIKit
import os

/// CTXI3: what the "Use sleep from Health" switch asks.
protocol HealthSleepAccess: AnyObject {
    /// False where Health doesn't exist (an iPad): the switch is hidden.
    var isAvailable: Bool { get }
    /// Asks for read access to sleep once; HealthKit never says whether it was granted.
    func request() async -> Bool
}

/// CTXI3: the owner's sleep in Apple Health, read only, and only while "Use sleep from Health" is on.
/// Read live when a day page loads and kept in that page's memory: never stored, backed up, mirrored, sent
/// to the server or to an AI provider. `SleepWindow` decides which sleep counts; this only reads.
final class HealthSleepSource: HealthSleepAccess, @unchecked Sendable {
    static let shared = HealthSleepSource()
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Health")
    private let store = HKHealthStore()
    private let sleepType = HKCategoryType(.sleepAnalysis)
    private let available: Bool?
    private let reader: (@Sendable (DateInterval) async -> [SleepWindow.Sample])?

    /// Tests pass a reader and availability in place of Health; the app uses Health itself.
    init(available: Bool? = nil, reader: (@Sendable (DateInterval) async -> [SleepWindow.Sample])? = nil) {
        self.available = available
        self.reader = reader
    }

    var isAvailable: Bool { available ?? HKHealthStore.isHealthDataAvailable() }

    /// Read only: Recap shares nothing with Health.
    func request() async -> Bool {
        guard isAvailable else { return false }
        do {
            try await store.requestAuthorization(toShare: [], read: [sleepType])
            return true
        } catch {
            Self.log.error("Health sleep access request failed")
            return false
        }
    }

    /// The day's wake and sleep times; nil with the switch off, no Health, or nothing to show.
    func day(_ day: String, settings: AccountSettings = .standard, timeZone: TimeZone = .current, now: Date = .now) async -> SleepWindow.Day? {
        guard settings.bool(forKey: SleepPreferences.enabledKey), isAvailable,
              let window = SleepWindow.readWindow(day, timeZone: timeZone) else { return nil }
        let samples: [SleepWindow.Sample]
        if let reader { samples = await reader(window) } else { samples = await self.samples(in: window) }
        let result = SleepWindow.day(day, samples: samples, timeZone: timeZone, now: now)
        return result.isEmpty ? nil : result
    }

    /// Every sleep sample overlapping the window, from all sources. Denied access reads as no samples.
    private func samples(in window: DateInterval) async -> [SleepWindow.Sample] {
        let predicate = HKQuery.predicateForSamples(withStart: window.start, end: window.end, options: [])
        let descriptor = HKSampleQueryDescriptor(predicates: [.categorySample(type: sleepType, predicate: predicate)],
                                                 sortDescriptors: [SortDescriptor(\.startDate)])
        do {
            let found = try await descriptor.result(for: store)
            return found.compactMap(Self.sample)
        } catch {
            Self.log.error("Health sleep read failed")
            return []
        }
    }

    private static func sample(_ sample: HKCategorySample) -> SleepWindow.Sample? {
        guard let value = HKCategoryValueSleepAnalysis(rawValue: sample.value) else { return nil }
        let stage: SleepWindow.Stage
        switch value {
        case .inBed: stage = .inBed
        case .awake: stage = .awake
        case .asleepUnspecified: stage = .asleepUnspecified
        case .asleepCore: stage = .asleepCore
        case .asleepDeep: stage = .asleepDeep
        case .asleepREM: stage = .asleepREM
        @unknown default: return nil
        }
        return SleepWindow.Sample(start: sample.startDate, end: sample.endDate, stage: stage)
    }
}

/// CTXI3: loads a day page's sleep times when the page opens, when the switch changes and when the app
/// comes back (the Watch writes the night in the morning). A modifier so the page's own chain stays short.
struct DaySleepLoading: ViewModifier {
    let day: String
    @Binding var sleep: SleepWindow.Day?
    @ObservedObject var settings: AccountSettings = .standard
    @State private var refresh = 0

    func body(content: Content) -> some View {
        content
            .task(id: "\(day)|\(settings.bool(forKey: SleepPreferences.enabledKey))|\(refresh)") {
                let loaded = await HealthSleepSource.shared.day(day, settings: settings)
                guard !Task.isCancelled else { return }
                if loaded != sleep { sleep = loaded }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in refresh += 1 }
    }
}
