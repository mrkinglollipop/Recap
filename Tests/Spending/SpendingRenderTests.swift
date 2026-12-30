import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class SpendingRenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UIUserInterfaceSizeClass)] = [("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private static let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]

    @MainActor func testCOST1ClaudeTodayAndCausesRenderAtBothDuoSizes() async throws {
        let f = try BatchFixture()
        let settings = ProviderSettings(defaults: f.defaults, keys: ClaudeFixtureKeys())
        settings.provider = .anthropic
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        sample(model: model, limit: SpendThreshold.noLimit, over: false)
        model.usedProviders = ["anthropic"]
        model.kinds = [KindSpend(id: "Extraction", today: 36000, month: 36000, unknown: 0, todayCalls: 1, monthCalls: 1, voiceEditCalls: 1),
                       KindSpend(id: "Summaries", today: 0, month: 0, unknown: 0),
                       KindSpend(id: "Ask", today: 0, month: 0, unknown: 0),
                       KindSpend(id: "Transcription", today: 1000, month: 1000, unknown: 0, todayCalls: 1, monthCalls: 1, retryCalls: 1)]
        for (pose, size, horizontal) in Self.poses {
            for (type, dynamic) in Self.types {
                try await capture(NavigationStack { SpendingDetailsView(model: model, refreshOnAppear: false) },
                                  name: "cost1-details-\(pose)-\(type)", size: size, horizontal: horizontal, dynamic: dynamic,
                                  expected: ["Today · Month", "Extraction", "after voice edits", "retries"], absent: [], folderName: "COST1-shots")
            }
        }
    }

    @MainActor func testCOST1StoppedTranscriptionIsAnAccessibleRetryButtonAtBothDuoSizes() async throws {
        let model = TranscriptsModel.shared
        let saved = model.transcriptionProgress
        defer { model.transcriptionProgress = saved }
        let conversation = RecapConversation(id: "cost1-retry", startMilliseconds: 100_000, endMilliseconds: 100_200,
                                             lines: [], aiTitle: "Saved draft")
        model.transcriptionProgress = [.init(segmentID: 1, importID: nil, start: 100_000, end: 100_200,
            progress: .init(completed: 1, total: 1), pending: false, blocked: TranscriptionRetry.stoppedMessage)]
        for (pose, size, horizontal) in Self.poses {
            for (type, dynamic) in Self.types {
                try await capture(NavigationStack { RecapView(conversation: conversation, playback: nil) },
                    name: "cost1-retry-\(pose)-\(type)", size: size, horizontal: horizontal, dynamic: dynamic,
                    expected: [TranscriptionRetry.stoppedMessage], folderName: "COST1-shots")
                let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("COST1-shots/cost1-retry-\(pose)-\(type).json")
                let nodes = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]])
                let button = try XCTUnwrap(nodes.first { ($0["label"] as? String)?.contains(TranscriptionRetry.stoppedMessage) == true && ($0["button"] as? Bool) == true })
                let frame = try XCTUnwrap(button["frame"] as? [String: Double])
                XCTAssertGreaterThanOrEqual(frame["height"] ?? 0, 44)
            }
        }
    }

    @MainActor func testNoLimitImproveConfirmationDoesNotClaimUpdatesAreHeld() async throws {
        let f = try BatchFixture()
        let settings = ProviderSettings(defaults: f.defaults, keys: ClaudeFixtureKeys())
        settings.provider = .anthropic
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        model.plan = ImprovePlan(scope: .everything, conversations: Array(1...25).map(Int64.init), rollups: [], held: 0,
                                 route: "batch", estimateMicroUSD: nil, needsConfirmation: true, needsExtraConfirmation: false,
                                 settings: .init(provider: "anthropic", model: "claude-opus-5-5", effort: "medium"), keys: [])
        for (pose, size, horizontal) in Self.poses {
            for (type, dynamic) in Self.types {
                try await capture(ImproveConfirmSheet(model: model), name: "13-improve-no-limit-confirm-\(pose)-\(type)",
                                  size: size, horizontal: horizontal, dynamic: dynamic,
                                  expected: ["Improve 25 Recaps?", "Cost", "Not known", "Cancel"],
                                  absent: ["Updates wait", "over your"], folderName: "SOF-shots")
            }
        }
    }

    /// SO-F: Spending (mock 7), Details (7a), the limit sheet with No Limit first, Improve Recaps
    /// (5h) idle, running and stopped, and Cheaper Route (5f), folded and unfolded at default type
    /// and AX5. Shots go to `SOF-shots/`.
    @MainActor func testSOFSpendingDetailsLimitImproveAndCheaperRoute() async throws {
        let f = try BatchFixture()
        let suite = "sof-spending-render-" + UUID().uuidString
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let keys = ClaudeFixtureKeys()
        f.defaults.set("Personal", forKey: "processing.claude.name.1"); f.defaults.set("Work", forKey: "processing.claude.name.2")
        let settings = ProviderSettings(defaults: f.defaults, keys: keys)
        settings.provider = .anthropic
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        let balance = OpenRouterBalance(defaults: local, settings: f.defaults, keys: keys, fetch: { _ in Data(#"{"data":{"limit_remaining":7.80}}"#.utf8) }, notify: { _ in })
        await balance.refresh(screenOpen: true)
        let now: Int64 = 1_794_405_720_000
        for (pose, size, horizontal) in Self.poses {
            for (type, dynamic) in Self.types {
                let suffix = "-\(pose)-\(type)"
                func shot<V: View>(_ view: V, _ name: String, _ expected: [String], absent: [String] = []) async throws {
                    try await capture(view, name: name + suffix, size: size, horizontal: horizontal, dynamic: dynamic, expected: expected, absent: absent, folderName: "SOF-shots")
                }
                sample(model: model, limit: 50_000_000, over: false)
                try await shot(NavigationStack { SpendingView(model: model, balance: balance, refreshOnAppear: false) }, "1-spending",
                               ["Spent this month", "$18.42", "$50 limit", "Resets", "Monthly Limit", "Claude Accounts", "Personal", "$14.10", "Work", "$4.32",
                                "OpenRouter", "Credit Left", "$7.80", "Warn Me Below", "$5", "Details"],
                               absent: ["Over your", "Half-Price Catch-Up", "Batch processing", "Improve"])
                sample(model: model, limit: 50_000_000, over: true)
                try await shot(NavigationStack { SpendingView(model: model, balance: balance, refreshOnAppear: false) }, "2-spending-over-limit",
                               ["Spent this month", "$54.10", "Over your $50 limit.", "See the 3 Waiting", "Claude Accounts"])
                sample(model: model, limit: SpendThreshold.noLimit, over: false)
                try await shot(NavigationStack { SpendingView(model: model, balance: balance, refreshOnAppear: false) }, "3-spending-no-limit",
                               ["Spent this month", "$54.10", "Resets", "Monthly Limit", "No Limit", "Claude Accounts", "Details"],
                               absent: ["limit.", "$50 limit", "Over your", "See the"])
                sample(model: model, limit: 50_000_000, over: false)
                try await shot(NavigationStack { SpendingDetailsView(model: model, refreshOnAppear: false) }, "4-details",
                               ["This Month", "Recaps", "$15.06", "Questions", "41 requests", "$3.31", "Key Checks", "$0.05", "Requests", "612",
                                "Cost Not Reported", "Not Sent Yet", "Waiting to Be Sent", "About $0.12", "4 requests", "Updates Waiting", "Counted on this iPhone."],
                               absent: ["Ask", "xAI"])
                try await shot(NavigationStack { SpendingView(model: model, balance: balance, refreshOnAppear: false) }.sheet(isPresented: .constant(true)) { MonthlyLimitSheet(current: SpendThreshold.noLimit, spent: 18_420_000, save: { _ in }) },
                               "5-monthly-limit", ["Monthly Limit", "No Limit", "Default", "$25", "$50", "$100", "$200", "Other Amount", "Save", "Cancel"])
                sample(model: model, limit: 50_000_000, over: true)
                try await shot(NavigationStack { UpdatesWaitingView(model: model, refreshOnAppear: false) }, "6-updates-waiting", ["Updates Waiting", "Club planning", "Update All 3"])
                model.progress = nil
                model.plan = ImprovePlan(scope: .everything, conversations: Array(1...12).map(Int64.init), rollups: [], held: 0, route: "live", estimateMicroUSD: 480_000,
                                         needsConfirmation: false, needsExtraConfirmation: false, settings: .init(provider: "anthropic", model: "claude-opus-5-5", effort: "medium"), keys: [])
                model.reasons = .init(olderModel: 12)
                try await shot(NavigationStack { ImproveView(model: model, refreshAutomatically: false) }, "7-improve",
                               ["Improve Recaps", "Model", "Opus 5.5", "Recaps to Improve", "Made with an older model", "12", "Your edits stay.", "Improve 12 Recaps", "About $0.48"])
                var running = ImproveProgress(id: 1, total: 12, done: 5, pending: 7, route: "live", cancelled: false)
                running.startedAt = now - 300_000; running.lastDoneAt = now - 10_000
                running.currentTitle = "Deck footing plan"; running.currentStart = now - 3_600_000
                running.spentMicroUSD = 210_000; running.estimateMicroUSD = 480_000
                model.progress = running
                try await shot(NavigationStack { ImproveView(model: model, refreshAutomatically: false, now: { now }) }, "8-improve-running",
                               ["Improving 12 recaps", "5 of 12 done", "Now", "Deck footing plan", "Time Left", "About 7 min", "Credit", "$0.21 of about $0.48", "Cancel", "Finished recaps stay."])
                model.progress = ImproveProgress(id: 1, total: 12, done: 5, pending: 0, route: "live", cancelled: true)
                try await shot(NavigationStack { ImproveView(model: model, refreshAutomatically: false) }, "9-improve-stopped", ["Stopped. 5 recaps improved."])
                model.progress = nil
                let route = BatchRouteState(defaults: f.defaults, appVersion: BatchRouteState.currentAppVersion)
                route.setOwnerEnabled(false)
                try await shot(NavigationStack { Form { CheaperRouteSection(settings: settings) }.navigationTitle("Advanced").navigationBarTitleDisplayMode(.inline) },
                               "10-cheaper-route-off", ["Half-Price Catch-Up", "Big jobs take about a day, at half price."])
                route.set(.verified); route.setOwnerEnabled(true)
                try await shot(NavigationStack { Form { CheaperRouteSection(settings: settings) }.navigationTitle("Advanced").navigationBarTitleDisplayMode(.inline) },
                               "11-cheaper-route-on", ["Half-Price Catch-Up", "Big jobs take about a day, at half price."])
                route.set(.unverified); route.setOwnerEnabled(false)
            }
        }
    }

    @MainActor func testSpendingWithoutAnOpenRouterKeyHasNoOpenRouterSection() async throws {
        let f = try BatchFixture()
        let suite = "sof-spending-render-" + UUID().uuidString
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(); try keys.save("fake", for: .anthropic)
        let settings = ProviderSettings(defaults: f.defaults, keys: keys)
        settings.provider = .anthropic
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        let balance = OpenRouterBalance(defaults: local, settings: f.defaults, keys: keys, fetch: { _ in XCTFail("No OpenRouter key"); return Data() }, notify: { _ in XCTFail("No OpenRouter key") })
        for (pose, size, horizontal) in Self.poses {
            for (type, dynamic) in Self.types {
                model.refresh()
                try await capture(NavigationStack { SpendingView(model: model, balance: balance, refreshOnAppear: false) }, name: "12-no-openrouter-key-\(pose)-\(type)",
                                  size: size, horizontal: horizontal, dynamic: dynamic, expected: ["Spent this month", "Monthly Limit", "No Limit", "Claude Accounts", "Account 1", "Details"],
                                  absent: ["Credit Left", "Warn Me Below", "Account 2"], folderName: "SOF-shots")
            }
        }
    }

    @MainActor private func sample(model: SpendingModel, limit: Int64, over: Bool) {
        var month = MonthSpend(); month.claudeMicroUSD = over || limit == SpendThreshold.noLimit ? 47_300_000 : 15_060_000; month.askMicroUSD = 3_310_000; month.askCalls = 41
        month.keyTestMicroUSD = 50_000; month.keyTestCalls = 1; month.calls = 612; month.unknownCost = 2; month.queued = 4; month.estimateMicroUSD = 120_000
        if over || limit == SpendThreshold.noLimit { month.askMicroUSD = 6_750_000 }
        month.claudeAccounts = ["1": 14_100_000, "2": 4_320_000]
        model.overview = SpendOverview(month: month, thresholdMicroUSD: limit, over: over, heldConversations: over ? 3 : 0, notOnCurrentModel: 0, route: .unverified, batchPaused: false)
        model.usedProviders = ["anthropic"]
        model.held = over ? [SpendHolds.Held(id: "1", title: "Club planning", day: "2026-11-10"), .init(id: "2", title: "Call with the roofer", day: "2026-11-09"), .init(id: "3", title: "Sunday dinner plans", day: "2026-11-07")] : []
        model.holdStatus = .init(holding: over, noEstimate: false, reconciling: false)
    }
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, horizontal: UIUserInterfaceSizeClass, dynamic: DynamicTypeSize, expected: [String], absent: [String] = [], folderName: String = "SP1-shots") async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent(folderName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await LiveAccessibility.host(view.environment(\.dynamicTypeSize, dynamic).environment(\.colorScheme, .dark).tint(.primary), size: size, sizeClass: horizontal) { host in
            host.window?.overrideUserInterfaceStyle = .dark
            host.window?.traitOverrides.preferredContentSizeCategory = dynamic == .accessibility5 ? .accessibilityExtraExtraExtraLarge : .large
            try await Task.sleep(for: .milliseconds(350))
            let canvas: UIView = host.window ?? host
            func scrollViews(_ view: UIView) -> [UIScrollView] {
                (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            var presented = host.window?.rootViewController
            while let next = presented?.presentedViewController { presented = next }
            let scrollRoot = presented?.view ?? canvas
            let scroll = scrollViews(scrollRoot).max { $0.contentSize.height < $1.contentSize.height }
            var allLabels = ""
            var step = 0
            repeat {
                let nodes = LiveAccessibility.elements(in: canvas)
                XCTAssertFalse(nodes.isEmpty, name)
                allLabels += "\n" + nodes.map(\.label).joined(separator: "\n")
                let tree = nodes.map { node -> [String: Any] in
                    let frame = node.object.accessibilityFrame
                    return ["label": node.label, "button": node.isButton, "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
                }
                let shot = name + (step == 0 ? "" : "-scroll-\(step)")
                try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(shot + ".json"))
                let image = UIGraphicsImageRenderer(size: size).image { _ in canvas.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(shot + ".png"))
                guard let scroll else { break }
                let end = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                if scroll.contentOffset.y >= end - 1 { break }
                let next = min(end, scroll.contentOffset.y + max(100, scroll.bounds.height * 0.65))
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: next), animated: false)
                host.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(150))
                step += 1
            } while step < 20
            for label in expected { XCTAssertTrue(allLabels.contains(label), "\(name): missing \(label) in \(allLabels)") }
            for label in absent { XCTAssertFalse(allLabels.contains(label), "\(name): unexpectedly showed \(label)") }

        }
    }
}


extension SpendingRenderTests {
    @MainActor func testCST1LocalSpendListAtBothPosesAndLargestType() async throws {
        let f = try BatchFixture()
        let suite = "cst1-render-" + UUID().uuidString
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let keys = FakeProviderKeys(); try keys.save("fake", for: .openrouter)
        let settings = ProviderSettings(defaults: f.defaults, keys: keys)
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        let balance = OpenRouterBalance(defaults: local, settings: f.defaults, keys: keys, fetch: { _ in Data(#"{"data":{"limit_remaining":23.12}}"#.utf8) }, notify: { _ in })
        await balance.refresh(screenOpen: true)
        model.refresh()
        model.kinds = [KindSpend(id: "Extraction", today: 123_000, month: 4_560_000, unknown: 0),
                       KindSpend(id: "Summaries", today: 20_000, month: 450_000, unknown: 0),
                       KindSpend(id: "Ask", today: 300_000, month: 2_000_000, unknown: 0),
                       KindSpend(id: "Transcription", today: 10_000, month: 600_000, unknown: 1)]
        for (pose, size, horizontal) in [("folded", CGSize(width: 466,height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951,height: 669), .regular)] {
            for (type, dynamic) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                model.usedProviders = ["openrouter"]
                try await capture(NavigationStack { SpendingDetailsView(model: model, refreshOnAppear: false) },
                    name: "spend-" + pose + "-" + type, size: size, horizontal: horizontal, dynamic: dynamic,
                    expected: ["Today · Month", "Extraction", "Summaries", "Ask", "Transcription", "$0.12", "$4.56", "1 not reported this month"], folderName: "CST1-shots")
            }
        }
    }
}

extension SpendingRenderTests {
    @MainActor func testRFR1LoopCauseAtBothPosesAndLargestType() async throws {
        let f = try BatchFixture()
        let settings = ProviderSettings(defaults: f.defaults, keys: ClaudeFixtureKeys())
        let model = SpendingModel(settings: settings, defaults: f.defaults, database: { f.q.database }, kick: {}, cancelBatch: { _ in })
        sample(model: model, limit: SpendThreshold.noLimit, over: false)
        model.refreshCauses = [.init(id: "day:2026-11-14:1", at: 1, reason: RefreshInputs.loopReason)]
        for (pose, size, horizontal) in Self.poses {
            for (type, dynamic) in Self.types {
                // Refresh Causes is in Diagnostics.
                try await capture(NavigationStack { RefreshCausesScreen(causes: model.refreshCauses, load: false) },
                    name: "refresh-cause-\(pose)-\(type)", size: size, horizontal: horizontal, dynamic: dynamic,
                    expected: ["Refresh Causes", "Day 2026-11-14", "Other updates continue."], folderName: "RFR1-shots")
            }
        }
    }
}
