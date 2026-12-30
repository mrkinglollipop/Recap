import XCTest
@testable import Recap

/// Signed archives read CODE_SIGN_ENTITLEMENTS before any build phase runs, so it must name a checked-in file.
/// A generated path broke store builds twice (K1, then the A10 merge).
final class SigningConfigTests: XCTestCase {
    private let root = RepoFile.url("")

    func testEntitlementsAreStaticCheckedInFiles() throws {
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let lines = project.split(separator: "\n").map(String.init)
        let entitlementLines = lines.filter { $0.contains("CODE_SIGN_ENTITLEMENTS:") || $0.contains("RECAP_ENTITLEMENTS_") }
        XCTAssertFalse(entitlementLines.isEmpty)
        for line in entitlementLines {
            XCTAssertFalse(line.contains("DERIVED_FILE_DIR") || line.contains("BUILT_PRODUCTS_DIR"), "Entitlements must not be generated: \(line)")
        }
        for line in lines where line.contains("RECAP_ENTITLEMENTS_") && line.contains("Config/") {
            let path = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), "Missing entitlements file: \(path)")
        }
        for line in lines where line.contains("CODE_SIGN_ENTITLEMENTS: Config/") {
            let path = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
        }
    }

    func testReleaseResolvesFullStaticEntitlementsAndProductionPush() throws {
        let settings = try settings(configuration: "Release")
        XCTAssertEqual(settings["CODE_SIGN_ENTITLEMENTS"] as? String, "Config/Recap-SignIn-Push.entitlements")
        XCTAssertEqual(settings["RECAP_SIGN_IN_WITH_APPLE"] as? String, "YES")
        XCTAssertEqual(settings["RECAP_CLAUDE_PUSH"] as? String, "YES")
        XCTAssertEqual(settings["RECAP_APNS_ENVIRONMENT"] as? String, "production")
        let host = PasskeyAuthorization.relyingParty
        XCTAssertFalse(host.isEmpty)
        XCTAssertEqual(settings["RECAP_PASSKEY_DOMAIN"] as? String, "webcredentials:" + host)
        XCTAssertEqual(settings["RECAP_SERVER_ENABLED"] as? String, "YES")
        XCTAssertEqual(settings["RECAP_SERVER_HOST"] as? String, host)
        let path = try XCTUnwrap(settings["CODE_SIGN_ENTITLEMENTS"] as? String)
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        var resolved = String(decoding: data, as: UTF8.self)
        for (key, value) in settings { resolved = resolved.replacingOccurrences(of: "$(\(key))", with: "\(value)") }
        XCTAssertFalse(resolved.contains("$("), "Every Release entitlement must resolve")
        let actual = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(resolved.utf8), format: nil) as? NSDictionary)
        let expected: NSDictionary = [
            "com.apple.developer.applesignin": ["Default"],
            "com.apple.developer.associated-domains": ["webcredentials:" + host],
            "aps-environment": "production",
            "com.apple.developer.icloud-container-identifiers": [RecapIdentity.iCloudContainer],
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.kernel.increased-memory-limit": true,
            "com.apple.developer.kernel.extended-virtual-addressing": true,
            "com.apple.developer.background-tasks.continued-processing.inference": true,
            "com.apple.developer.background-tasks.continued-processing.gpu": true,
            // CTXI3: sleep from Health on the day page (NSHealthShareUsageDescription in Config/Info.plist).
            "com.apple.developer.healthkit": true,
            // The Pause/Resume control's shared status with the RecapWidgets extension.
            "com.apple.security.application-groups": [RecapIdentity.appGroup]
        ]
        XCTAssertEqual(actual, expected)
    }

    func testDebugKeepsExistingCapabilitiesAndGeneratedInfoFlags() throws {
        let settings = try settings(configuration: "Debug")
        XCTAssertEqual(settings["CODE_SIGN_ENTITLEMENTS"] as? String, "$(RECAP_ENTITLEMENTS_$(RECAP_CLAUDE_PUSH))")
        XCTAssertEqual(settings["RECAP_ENTITLEMENTS_NO"] as? String, "Config/Recap-SignIn.entitlements")
        XCTAssertEqual(settings["RECAP_SIGN_IN_WITH_APPLE"] as? String, "YES")
        XCTAssertEqual(settings["RECAP_CLAUDE_PUSH"] as? String, "NO")
        XCTAssertEqual(settings["RECAP_APNS_ENVIRONMENT"] as? String, "development")
        XCTAssertEqual(settings["RECAP_PASSKEY_DOMAIN"] as? String, "webcredentials:" + PasskeyAuthorization.relyingParty + "?mode=developer")
        XCTAssertEqual(settings["RECAP_SERVER_ENABLED"] as? String, "YES")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "RecapSignInWithApple") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "RecapServerEnabled") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "RecapClaudePush") as? Bool, false)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "RecapAPNsEnvironment") as? String, "sandbox")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "RecapServerURL") as? String, "https://" + (settings["RECAP_SERVER_HOST"] as? String ?? ""))
    }

    /// The built app reads back exactly the identity Config/Recap.xcconfig resolves to: one source for the bundle id,
    /// App Group, iCloud container, server and crash-report key.
    func testBuiltAppCarriesTheConfiguredIdentity() throws {
        let settings = try settings(configuration: "Debug")
        XCTAssertEqual(Bundle.main.bundleIdentifier, settings["RECAP_BUNDLE_ID"] as? String)
        XCTAssertEqual(RecapIdentity.bundleID, settings["RECAP_BUNDLE_ID"] as? String)
        XCTAssertEqual(RecapIdentity.appGroup, settings["RECAP_APP_GROUP"] as? String)
        XCTAssertEqual(RecapIdentity.iCloudContainer, settings["RECAP_ICLOUD_CONTAINER"] as? String)
        XCTAssertEqual(RecapIdentity.urlScheme, RecapIdentity.bundleID)
        XCTAssertEqual(RecordingControl.appGroup, RecapIdentity.appGroup)
        let dsn = (settings["RECAP_SENTRY_DSN"] as? String).flatMap { $0.isEmpty ? nil : "https://" + $0 } ?? ""
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "RecapSentryDSN") as? String, dsn)
        XCTAssertEqual(CrashReporting.dsn, dsn.isEmpty ? nil : dsn)
        let schemes = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertEqual(schemes, [RecapIdentity.urlScheme])
        let tasks = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        XCTAssertTrue(tasks.allSatisfy { $0.hasPrefix(RecapIdentity.bundleID + ".") }, "\(tasks)")
    }

    func testServerLaunchGateIsIndependentOfSigningCapabilities() {
        // Release can carry every entitlement without exposing an offline account flow.
        XCTAssertFalse(AccountConfiguration.enabled(info: ["RecapSignInWithApple": true, "RecapServerEnabled": false, "RecapClaudePush": true]))
        XCTAssertFalse(AccountConfiguration.enabled(info: ["RecapSignInWithApple": true]))
        XCTAssertFalse(AccountConfiguration.enabled(info: ["RecapServerEnabled": true]))
        XCTAssertTrue(AccountConfiguration.enabled(info: ["RecapSignInWithApple": true, "RecapServerEnabled": true]))
    }

    private func settings(configuration: String) throws -> [String: Any] {
        // Xcode Cloud's test runner has no checkout and the generated pbxproj is deliberately not snapshotted.
        // Read the checked-in XcodeGen source of truth instead: Config/Recap.xcconfig (the project's identity, with its
        // optional includes), then the target's base settings and overrides, which win, then resolve $(SETTING)s.
        var raw = try xcconfig("Config/Recap.xcconfig")
        let lines = try String(contentsOf: RepoFile.url("project.yml"), encoding: .utf8).components(separatedBy: .newlines)
        var result: [String: Any] = [:], inTarget = false, section: String?
        for line in lines {
            if line == "  Recap:" { inTarget = true; continue }
            if inTarget && line.hasPrefix("  ") && !line.hasPrefix("    ") { break }
            guard inTarget else { continue }
            if line == "      base:" { section = "base"; continue }
            if line == "        \(configuration):" { section = configuration; continue }
            if line.hasPrefix("        ") && !line.hasPrefix("          ") && line.hasSuffix(":") { section = nil }
            let expectedIndent = section == "base" ? "        " : "          "
            guard (section == "base" || section == configuration), line.hasPrefix(expectedIndent),
                  let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") { value.removeFirst(); value.removeLast() }
            result[key] = value
        }
        for (key, value) in result { raw[key] = value as? String }
        var resolved: [String: Any] = [:]
        for key in raw.keys where key != "CODE_SIGN_ENTITLEMENTS" { resolved[key] = resolve(raw[key] ?? "", in: raw) }
        resolved["CODE_SIGN_ENTITLEMENTS"] = raw["CODE_SIGN_ENTITLEMENTS"]
        return resolved
    }

    /// `KEY = value` lines of an xcconfig and its `#include?` files (relative to Config/), later lines winning.
    private func xcconfig(_ path: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for line in try String(contentsOf: RepoFile.url(path), encoding: .utf8).components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("#include") {
                let name = text.split(separator: "\"").dropFirst().first.map(String.init) ?? ""
                let file = "Config/" + name
                if RepoFile.existingURL(file) != nil {
                    result.merge(try xcconfig(file)) { $1 }
                } else {
                    XCTAssertTrue(text.hasPrefix("#include?"), "Missing required include \(file)")
                }
                continue
            }
            guard !text.hasPrefix("//"), let equals = text.firstIndex(of: "=") else { continue }
            result[text[..<equals].trimmingCharacters(in: .whitespaces)] = text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    /// Expands `$(NAME)` from `settings` as Xcode does: an unset name is empty.
    private func resolve(_ value: String, in settings: [String: String]) -> String {
        var result = value
        for _ in 0..<50 {
            guard let match = result.range(of: #"\$\([A-Za-z0-9_]*\)"#, options: .regularExpression) else { break }
            let name = String(result[match].dropFirst(2).dropLast())
            result.replaceSubrange(match, with: name.isEmpty ? "" : settings[name] ?? "")
        }
        return result
    }
}
