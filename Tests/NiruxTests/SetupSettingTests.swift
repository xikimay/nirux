import XCTest
@testable import Nirux

final class SetupSettingTests: XCTestCase {
    private func values(_ change: (inout SetupSetting.Values) -> Void = { _ in }) -> SetupSetting.Values {
        var values = SetupSetting.Values(space: SpaceDefaults(), app: PersistedSettings())
        change(&values)
        return values
    }

    private func apply(_ asked: [String: Any], to values: SetupSetting.Values) throws -> SetupSetting.Change {
        try SetupSetting.apply(asked, to: values, inSpace: "acme").get()
    }

    private func refusal(_ asked: [String: Any], to values: SetupSetting.Values) -> String? {
        guard case .failure(let problem) = SetupSetting.apply(asked, to: values, inSpace: "acme") else { return nil }
        return problem.message
    }

    /// A switch added to a space must say who moves it, and an agent only
    /// moves one to the side Nirux takes when it can't read the file.
    func testEverySwitchOfASpaceSaysWhoMovesIt() throws {
        let all = Dictionary(uniqueKeysWithValues: SetupSetting.all(inSpace: "acme").map { ($0.name, $0) })
        let users: Set<SpaceDefaults.CodingKeys> = [.team, .leadStartsTasks, .reviewChecklist, .claudeModelSplit, .keepsConversations, .claudeSandbox]
        for item in SpaceDefaults.switches {
            let setting = try XCTUnwrap(all[item.name.rawValue], item.name.rawValue)
            for side in [true, false] {
                let now = values { $0.space[keyPath: item.key] = !side }
                XCTAssertEqual(setting.allows(.flag(side), now), !users.contains(item.name) && side == item.safe, "\(item.name) \(side)")
            }
        }
    }

    func testOneRefusalChangesNothingAndSaysWhoseClickItIs() throws {
        let refused = try XCTUnwrap(refusal(
            ["showCatchUp": false, "tasksQueuePullRequests": true, "environment": ["A": "b"], "stuckAgentMinutes": 7], to: values()
        ))
        XCTAssertTrue(refused.hasPrefix("Nothing was changed."), refused)
        XCTAssertTrue(refused.contains("“Allow tasks to queue their own pull request” in Space Settings › Lead"), refused)
        XCTAssertTrue(refused.contains("environment isn't a setting this tool changes"), refused)
        XCTAssertTrue(refused.contains("stuckAgentMinutes takes 0, 5, 10, 15, 30, 60."), refused)
        XCTAssertNotNil(refusal(["showCatchUp": 0], to: values()), "a number is no switch")
    }

    func testWhatIsSetSoAlreadyIsNoChange() throws {
        XCTAssertEqual(try apply(["leadStartsMergeQueue": false, "team": true, "taskBudget": 0], to: values { $0.space.taskBudget = 0 }).changed.map(\.name), [])
    }

    func testAModeOnlyGoesToOneThatAsksMore() throws {
        let bypass = values { $0.app.claudeLaunchMode = .bypassPermissions }
        let stricter = try apply(["claudeLaunchMode": "acceptEdits"], to: bypass)
        XCTAssertEqual(stricter.values.space.claudeLaunchMode, .acceptEdits)
        XCTAssertNotNil(refusal(["claudeLaunchMode": "bypassPermissions"], to: stricter.values))
        XCTAssertNotNil(refusal(["claudeLaunchMode": "manual"], to: values()), "the user's own configuration may ask more")
        XCTAssertNoThrow(try apply(["claudeLaunchMode": "plan"], to: values()))
        XCTAssertNotNil(refusal(["claudeLaunchMode": "default"], to: bypass), "it may ask less")
    }

    func testABudgetOnlyGoesDown() throws {
        let choices = SpaceDefaults.taskBudgetChoices.filter { $0 > 0 }.sorted()
        let (low, high) = (try XCTUnwrap(choices.first), try XCTUnwrap(choices.last))
        XCTAssertEqual(try apply(["taskBudget": low], to: values { $0.space.taskBudget = high }).values.space.taskBudget, low)
        XCTAssertNotNil(refusal(["taskBudget": high], to: values { $0.space.taskBudget = low }))
        XCTAssertNotNil(refusal(["taskBudget": 0], to: values { $0.space.taskBudget = low }), "0 is no limit")
        XCTAssertNoThrow(try apply(["taskBudget": high], to: values { $0.space.taskBudget = 0 }))
    }

    /// Settings' file says nothing for the default, and reads back as it.
    func testUndoKnowsADefaultReadBack() throws {
        let change = try apply(["claudeNoFlicker": true], to: values { $0.app.claudeNoFlicker = false })
        XCTAssertTrue(try XCTUnwrap(change.changed.first).isSame(change.values, values { $0.app.claudeNoFlicker = true }))
    }

    func testASwitchAnotherOneDecidesForNamesIt() throws {
        let refused = try XCTUnwrap(refusal(["cloudJournal": false], to: values { $0.app.showsAllSpacesInCloud = true }))
        XCTAssertTrue(refused.contains("“Show all my spaces” in Settings › Nirux Cloud"), refused)
    }

    /// Nirux Cloud off drops the profiles shown there: Undo brings them back.
    func testUndoBringsBackWhatWentWithASwitch() throws {
        let before = values {
            $0.space.cloudJournal = true
            $0.space.cloudAgentProfiles = true
            $0.space.cloudLeadProfileID = "p-1"
        }
        let change = try apply(["cloudJournal": false], to: before)
        XCTAssertNil(change.values.space.cloudLeadProfileID)
        var undone = change.values
        for setting in change.changed {
            XCTAssertTrue(setting.isSame(undone, change.values))
            setting.copy(from: before, to: &undone)
        }
        XCTAssertEqual(undone.space, before.space)
    }
}
