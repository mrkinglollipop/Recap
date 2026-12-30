import XCTest
@testable import Recap

/// Settings redo, part 2: AI › Accounts shows Claude and OpenAI accounts as one list. Order, In Use and the one
/// Switch Automatically switch; never wording.
final class AIAccountListTests: XCTestCase {
    private func account(_ id: String, _ status: ClaudeAccountStatus = .working) -> ClaudeAccount {
        ClaudeAccount(id: id, name: "Account " + id, status: status)
    }
    private func vendor(_ provider: ProcessingProvider, _ accounts: [ClaudeAccount], inUse: String? = nil, used: Bool = false,
                        checking: Set<String> = [], switching: Bool = true) -> AIAccountList.Vendor {
        AIAccountList.Vendor(vendor: provider, accounts: accounts, inUse: inUse, usedByRecaps: used, checking: checking,
                             switchAutomatically: switching)
    }

    func testClaudeComesFirstAndEachVendorKeepsItsFailoverOrder() {
        let items = AIAccountList.items([
            vendor(.openai, [account("o2"), account("o1")]),
            vendor(.anthropic, [account("c3"), account("c1"), account("c2")])
        ])
        XCTAssertEqual(items.map(\.vendor), [.anthropic, .anthropic, .anthropic, .openai, .openai])
        XCTAssertEqual(items.compactMap { item -> String? in if case .account(let a) = item.kind { return a.id }; return nil },
                       ["c3", "c1", "c2", "o2", "o1"])
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "Ids stay unique across vendors")
    }

    func testInUseOnlyForTheAccountRecapsRunOnNow() {
        let items = AIAccountList.items([
            vendor(.anthropic, [account("c1", .outOfCredit), account("c2")], inUse: "c2", used: true),
            vendor(.openai, [account("o1")], inUse: "o1", used: false)
        ])
        XCTAssertEqual(items.filter(\.inUse).map(\.id), ["anthropic:c2"], "An OpenAI account is not In Use while recaps use Claude")
    }

    func testAVendorWithoutAccountsIsOneNoKeyRowUnlessThereAreNone() {
        let some = AIAccountList.items([vendor(.anthropic, [account("c1")]), vendor(.openai, [])])
        XCTAssertEqual(some.last?.kind, .noKey)
        XCTAssertEqual(some.last?.vendor, .openai)
        XCTAssertTrue(AIAccountList.items([vendor(.anthropic, []), vendor(.openai, [])]).isEmpty, "No accounts at all is the empty state")
    }

    func testCheckingFollowsTheAccount() {
        let items = AIAccountList.items([vendor(.anthropic, [account("c1"), account("c2")], checking: ["c2"])])
        XCTAssertEqual(items.map(\.checking), [false, true])
    }

    func testOneSwitchAutomaticallySetsOnlyVendorsWithAccounts() {
        let claudeOnly = AIAccountList.autoSwitch([vendor(.anthropic, [account("c1")]), vendor(.openai, [], switching: false)])
        XCTAssertEqual(claudeOnly.sets, [.anthropic], "A vendor with no accounts is never written")
        XCTAssertTrue(claudeOnly.isOn, "A vendor with no accounts does not hold the switch off")
        XCTAssertEqual(claudeOnly.offFor, [])
        let none = AIAccountList.autoSwitch([vendor(.anthropic, [], switching: false), vendor(.openai, [])])
        XCTAssertEqual(none.sets, [], "With no accounts at all the switch writes nothing")
        XCTAssertFalse(none.isOn)
    }

    func testDifferingVendorsShowAMixedStateNamingTheOneThatIsOff() {
        let mixed = AIAccountList.autoSwitch([vendor(.openai, [account("o1")], switching: false), vendor(.anthropic, [account("c1")])])
        XCTAssertFalse(mixed.isOn, "On only when every vendor with accounts switches")
        XCTAssertEqual(mixed.offFor, [.openai], "The vendor that is off is named, not silently overwritten")
        XCTAssertEqual(mixed.sets, [.anthropic, .openai])
        let allOff = AIAccountList.autoSwitch([vendor(.anthropic, [account("c1")], switching: false),
                                               vendor(.openai, [account("o1")], switching: false)])
        XCTAssertFalse(allOff.isOn)
        XCTAssertEqual(allOff.offFor, [], "Off for all is not mixed")
        let allOn = AIAccountList.autoSwitch([vendor(.anthropic, [account("c1")]), vendor(.openai, [account("o1")])])
        XCTAssertTrue(allOn.isOn)
        XCTAssertEqual(allOn.offFor, [])
    }
}
