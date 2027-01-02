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

    /// What only the user's click sets of `asked`.
    private func asks(_ asked: [String: Any], proposed: Set<String> = [], to values: SetupSetting.Values) throws -> [String] {
        try SetupSetting.apply(asked, proposed: proposed, to: values, inSpace: "acme").get().asks.map(\.line)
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

    /// Off, it gives up what merged without asking.
    func testOnlyTheUserTurnsOffWhatHappenedWhileAway() throws {
        XCTAssertEqual(try asks(["showCatchUp": false], to: values()).count, 1)
        XCTAssertEqual(try asks(["showCatchUp": true], to: values { $0.app.showCatchUp = false }), [])
    }

    func testOneRefusalChangesNothingAndSaysWhoseClickItIs() throws {
        let refused = try XCTUnwrap(refusal(
            ["agentCirclingHint": false, "tasksQueuePullRequests": true, "team": false, "environment": ["A": "b"], "stuckAgentMinutes": 7], to: values()
        ))
        XCTAssertTrue(refused.hasPrefix("Nothing was changed."), refused)
        XCTAssertTrue(refused.contains("“Lead and team” in Space Settings › Lead"), refused)
        XCTAssertFalse(refused.contains("tasksQueuePullRequests"), refused)
        XCTAssertTrue(refused.contains("environment isn't a setting this tool changes"), refused)
        XCTAssertTrue(refused.contains("stuckAgentMinutes takes 0, 5, 10, 15, 30, 60."), refused)
        XCTAssertNotNil(refusal(["agentCirclingHint": 0], to: values()), "a number is no switch")
    }

    func testWhatIsSetSoAlreadyIsNoChange() throws {
        XCTAssertEqual(try apply(["leadStartsMergeQueue": false, "team": true, "taskBudget": 0], to: values { $0.space.taskBudget = 0 }).changed.map(\.name), [])
    }

    /// In the file without counting, a merge right is off, and turning it off takes it out.
    func testARightThatDoesntCountIsStillTakenOut() throws {
        let change = try apply(["leadStartsMergeQueue": false], to: values { $0.space.leadStartsMergeQueue = false })
        XCTAssertEqual(change.changed.map(\.name), ["leadStartsMergeQueue"])
        XCTAssertNil(change.values.space.leadStartsMergeQueue)
    }

    /// Given alone, it would wait for the day the other one is on.
    func testWhatDoesNothingAloneIsAskedWithTheOther() throws {
        for (alone, other) in [
            ("leadStartsMergeQueueWithoutLocalReview", "leadStartsMergeQueue"), ("cloudAgentProfiles", "cloudJournal"),
            ("quotaContinuityLead", "continueAtPlanLimit"), ("quotaContinuityKept", "continueAtPlanLimit"),
            ("quotaContinuitySquads", "continueAtPlanLimit"),
        ] {
            let refused = try XCTUnwrap(refusal([alone: true], to: values()), alone)
            XCTAssertTrue(refused.contains("\(alone) does nothing without “"), refused)
            XCTAssertEqual(try asks([alone: true, other: true], to: values()).count, 2)
            let card = SetupAsk(settings: [.init(name: alone, value: .flag(true))]).card(.init(values: values()), inSpace: "acme")
            XCTAssertTrue(card.lines.first?.warnings.first?.hasPrefix("Does nothing without “") == true, "\(card.lines)")
        }
        XCTAssertEqual(try asks(["cloudAgentProfiles": true], to: values { $0.app.showsAllSpacesInCloud = true }).count, 1)
        let alone = values { $0.space.team = false }
        XCTAssertTrue(refusal(["dayPlan": true], to: alone)?.contains("dayPlan does nothing without “Lead and team”") == true)
        XCTAssertEqual(try asks(["dayPlan": true, "lead": true], to: alone).count, 2)
        XCTAssertEqual(try asks(["leadStartsTasks": false, "reviewChecklist": false], to: alone).count, 2, "tasks follow these without a Lead")
        let both = values { ($0.space.leadStartsMergeQueue, $0.space.leadStartsMergeQueueWithoutLocalReview) = (true, true) }
        let off: [String: Any] = ["leadStartsMergeQueue": false, "leadStartsMergeQueueWithoutLocalReview": false]
        XCTAssertEqual(try asks(off, proposed: Set(off.keys), to: both).count, 2, "going off needs nothing")
    }

    func testTheHandoffSwitchMovesTheModeThatDecides() throws {
        let custom = values { ($0.space.quotaContinuityMode, $0.space.quotaContinuityDestinations) = (.automatic, [.init(provider: .codex)]) }
        XCTAssertEqual(try apply(["continueAtPlanLimit": false], to: custom).values.space.effectiveQuotaContinuityMode, .off)
        let setting = try XCTUnwrap(SetupSetting.named(inSpace: "acme")["continueAtPlanLimit"])
        let asking = values { $0.space.quotaContinuityMode = .ask }
        XCTAssertEqual(setting.value(asking), .flag(false))
        var now = asking
        setting.set(.flag(true), &now)
        XCTAssertEqual(now.space.effectiveQuotaContinuityMode, .automatic)
        setting.copy(from: asking, to: &now)
        XCTAssertEqual(now.space.effectiveQuotaContinuityMode, .ask, "Undo")
        XCTAssertNil(refusal(["quotaContinuityLead": true], to: asking), "Ask before continuing counts too")
    }

    func testAModeOnlyGoesToOneThatAsksMore() throws {
        let bypass = values { $0.app.claudeLaunchMode = .bypassPermissions }
        let stricter = try apply(["claudeLaunchMode": "acceptEdits"], to: bypass)
        XCTAssertEqual(stricter.values.space.claudeLaunchMode, .acceptEdits)
        XCTAssertEqual(try asks(["claudeLaunchMode": "bypassPermissions"], to: stricter.values), [#"claudeLaunchMode="bypassPermissions""#])
        XCTAssertEqual(try asks(["claudeLaunchMode": "manual"], to: values()).count, 1, "the user's own configuration may ask more")
        XCTAssertEqual(try asks(["claudeLaunchMode": "plan"], to: values()), [])
        XCTAssertEqual(try asks(["claudeLaunchMode": "default"], to: bypass).count, 1, "it may ask less")
    }

    func testABudgetOnlyGoesDown() throws {
        let choices = SpaceDefaults.taskBudgetChoices.filter { $0 > 0 }.sorted()
        let (low, high) = (try XCTUnwrap(choices.first), try XCTUnwrap(choices.last))
        XCTAssertEqual(try apply(["taskBudget": low], to: values { $0.space.taskBudget = high }).values.space.taskBudget, low)
        XCTAssertEqual(try asks(["taskBudget": high], to: values { $0.space.taskBudget = low }).count, 1)
        XCTAssertEqual(try asks(["taskBudget": 0], to: values { $0.space.taskBudget = low }).count, 1, "0 is no limit")
        XCTAssertEqual(try asks(["taskBudget": high], to: values { $0.space.taskBudget = 0 }), [])
    }

    /// Settings' file says nothing for the default, and reads back as it.
    func testUndoKnowsADefaultReadBack() throws {
        let change = try apply(["claudeNoFlicker": true], to: values { $0.app.claudeNoFlicker = false })
        XCTAssertTrue(try XCTUnwrap(change.changed.first).isSame(change.values, values { $0.app.claudeNoFlicker = true }))
    }

    func testNoCardDeletesWhatUndoCantBringBack() throws {
        let refused = try XCTUnwrap(refusal(["keepsConversations": false], to: values()))
        XCTAssertTrue(refused.contains("is the user's click: “Keep conversations” in Space Settings › General"), refused)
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

    // MARK: The card

    /// The user reads what each click gives: a setting added to the catalogue needs its words.
    func testEveryClickSaysWhatItGives() {
        let some = values { ($0.app.claudeLaunchMode, $0.app.codexLaunchMode, $0.app.agyLaunchMode, $0.space.taskBudget) = (.plan, .readOnly, .plan, 0) }
        for setting in SetupSetting.all(inSpace: "acme") {
            for value in setting.choices where !setting.allows(value, some) && setting.isAskable(value) {
                XCTAssertFalse(setting.gives(value, some).hasPrefix("Sets it to"), setting.line(value))
            }
        }
    }

    func testWhatLetsAgentsActUnaskedNeverComesTicked() throws {
        let known = SetupSetting.named(inSpace: "acme")
        let rights = MergeRight.allCases.map { SetupAsk.Setting(name: $0.rawValue, value: .flag(true)) }
        let modes: [SetupAsk.Setting] = [
            .init(name: "claudeLaunchMode", value: .word("bypassPermissions")), .init(name: "codexLaunchMode", value: .word("bypass")),
            .init(name: "agyLaunchMode", value: .word("bypassPermissions")),
        ]
        for mode in modes { XCTAssertEqual(known[mode.name]?.choices.contains(mode.value), true, mode.line) }
        let asked = SetupAsk(settings: rights + modes)
        let state = SetupAsk.State(values: values())
        XCTAssertEqual(asked.card(state, inSpace: "acme").lines.map(\.startsTicked), Array(repeating: false, count: 6))
        let auto = SetupAsk(settings: [.init(name: "claudeLaunchMode", value: .word("auto")), .init(name: "dayPlan", value: .flag(true), isProposed: true)])
        XCTAssertEqual(auto.card(state, inSpace: "acme").lines.map(\.startsTicked), [true, false])
        let unknown = SetupAsk(settings: [.init(name: "claudeLaunchMode", value: .word("default"))]).card(state, inSpace: "acme")
        XCTAssertEqual(unknown.lines.first?.warnings, ["Claude Code’s own configuration decides, and may run commands without asking you."])
        let bare = SetupAsk(settings: [.init(name: "claudeDeniesIrreversible", value: .flag(false))]).card(state, inSpace: "acme")
        XCTAssertEqual(bare.lines.map(\.startsTicked), [false])
        XCTAssertEqual(bare.lines.first?.warnings, ["What such a command loses or gives away can’t be undone."])
        let unboxed = SetupAsk(settings: [.init(name: "claudeSandbox", value: .flag(false))]).card(state, inSpace: "acme")
        XCTAssertEqual(unboxed.lines.first?.warnings, ["Commands can then use the network and write outside their folder."])
        XCTAssertEqual(auto.card(state, inSpace: "acme").lines.first?.warnings, ["Commands that Claude Code finds safe run without asking you."])
    }

    /// Every mode that does something unasked says so: the others ask, or change nothing.
    func testOnlyTheModesThatAskSayNothing() {
        let quiet = SetupSetting.all(inSpace: "acme").filter { $0.name.hasSuffix("LaunchMode") }.flatMap { mode in
            mode.choices.filter { mode.warnings($0, values()).isEmpty }.map { "\(mode.name)=\($0.json)" }
        }
        XCTAssertEqual(quiet.sorted(), [
            #"agyLaunchMode="plan""#, #"claudeLaunchMode="dontAsk""#, #"claudeLaunchMode="manual""#, #"claudeLaunchMode="plan""#,
            #"codexLaunchMode="readOnly""#,
        ])
    }

    /// Given before the team or the Lead went, the right to merge is still there.
    func testTheTeamAndTheLeadSayThatMergesComeBack() throws {
        let known = SetupSetting.named(inSpace: "acme"), again = "What you allowed to merge without asking you counts again."
        let team = try XCTUnwrap(known["team"]), lead = try XCTUnwrap(known["lead"])
        let alone = values { ($0.space.team, $0.space.tasksQueuePullRequests) = (false, true) }
        XCTAssertEqual(team.warnings(.flag(true), alone), [again])
        XCTAssertEqual(lead.warnings(.flag(true), alone).last, again)
        XCTAssertNotEqual(lead.warnings(.flag(true), values { $0.space.tasksQueuePullRequests = true }).last, again, "with a team it counts already")
        XCTAssertEqual(lead.warnings(.flag(true), values { $0.space.leadStartsMergeQueue = true }).last, again)
        XCTAssertEqual(team.warnings(.flag(true), values { $0.space.team = false }), [])
    }

    /// Left on when the user turned the first switch off, it comes back with it.
    func testTheMergeRightSaysThatTheReviewIsSkippedToo() throws {
        let queue = try XCTUnwrap(SetupSetting.named(inSpace: "acme")["leadStartsMergeQueue"])
        XCTAssertEqual(queue.warnings(.flag(true), values()), ["A merge can’t be taken back."])
        XCTAssertEqual(queue.warnings(.flag(true), values { $0.space.leadStartsMergeQueueWithoutLocalReview = true }).last,
                       "“Allow without local code review” is on: the Lead merges without one.")
    }

    /// On for every space since: the card doesn't ask for it, and a click on it sets nothing.
    func testWhatAnotherSwitchTurnedOnLeavesTheCard() throws {
        let everywhere = values { $0.app.showsAllSpacesInCloud = true }
        let asked = SetupAsk(settings: [.init(name: "cloudJournal", value: .flag(true)), .init(name: "dayPlan", value: .flag(true))])
        XCTAssertEqual(asked.left(in: SetupAsk.State(values: everywhere), ofSpace: "acme").settings.map(\.name), ["dayPlan"])
        XCTAssertEqual(SetupSetting.named(inSpace: "acme")["cloudJournal"]?.idles(.flag(true), everywhere),
                       "does nothing while “Show all my spaces” in Settings › Nirux Cloud is on")
    }

    /// The card is worded from its lines' ids: what it asked is read back whole, whose idea each was too.
    func testAnAskReadsBackFromItsLines() throws {
        let asked = SetupAsk(settings: [
            .init(name: "taskBudget", value: .number(0), isProposed: true), .init(name: "claudeLaunchMode", value: .word("auto")),
            .init(name: "claudeDeniesIrreversible", value: .flag(false)),
        ], steps: [.gitHub, .iPhone])
        let card = asked.card(SetupAsk.State(values: values()), inSpace: "acme")
        let kept = Ask(card: card, by: .init(workspaceID: "w", agentUUID: "a"), id: "1", at: 0)
        XCTAssertEqual(SetupAsk(kept, inSpace: "acme"), asked)
        XCTAssertTrue(asked.subtracting(SetupAsk(lines: kept.lines, inSpace: "acme")).isEmpty, "the same thing, whoever asks for it")
    }

    func testTheCallsShape() throws {
        func parse(_ arguments: [String: Any]) -> Result<ChangeSetupTool.Call, LeadTools.ArgumentProblem> { ChangeSetupTool.parse(arguments) }
        for wrong: [String: Any] in [
            [:], ["settings": [String: Any]()], ["merge_queue": [String: Any](), "settings": ["dayPlan": true]], ["settings": ["dayPlan": true], "note": "x"],
            ["settings": ["dayPlan": true], "proposed": ["team"]], ["user_steps": ["mars"]], ["user_steps": "github"], ["ask_again": true],
        ] {
            if case .success = parse(wrong) { XCTFail("\(wrong)") }
        }
        guard case .success(.settings(let ask)) = parse(["settings": ["dayPlan": true], "proposed": ["dayPlan"], "user_steps": ["iphone", "github"]])
        else { return XCTFail("refused") }
        XCTAssertEqual(ask.proposed, ["dayPlan"])
        XCTAssertEqual(ask.steps, [.gitHub, .iPhone])
        XCTAssertFalse(ask.asksAgain)
    }
}
