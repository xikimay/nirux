import XCTest
@testable import Nirux

final class SetupReportTests: XCTestCase {
    private func report(
        in spaceID: String = "acme", agents: AgentCLIAvailability = .init(claudePath: "/bin/claude"), tools: InstallTools = InstallTools(),
        settings: PersistedSettings = PersistedSettings(), queues: [SetupReport.Queue] = [.init(repository: "widgets", problem: nil)],
        defaultsProblem: String? = nil, boardProblem: String? = nil, phone: PhoneSetup = .waits(.server), _ change: (inout SpaceDefaults) -> Void = { _ in }
    ) -> SetupReport {
        var defaults = SpaceDefaults()
        change(&defaults)
        return SetupReport(
            space: "Acme", spaceID: spaceID, repositories: ["widgets"],
            checklist: OnboardingChecklist(
                agents: agents, skills: .installed, hooks: AgentHooksStatus(claude: true, codex: true, installsHooks: true), tools: tools
            ),
            settings: settings, defaults: defaults, defaultsProblem: defaultsProblem, boardProblem: boardProblem, hasLead: true, phone: phone,
            shares: CloudShare.all(.init(space: defaults, app: settings), isLeadCardOn: false, isLeadThreadOn: true), keptAgents: [], queues: queues, hasRules: false
        )
    }

    private func feature(_ name: String, in report: SetupReport) throws -> SetupReport.Feature {
        try XCTUnwrap(report.features.first { $0.name == name })
    }

    /// The Lead's right to start a queue that has no settings does nothing: the answer says so.
    func testARightThatCantServeYetIsSaid() throws {
        let unset = [SetupReport.Queue(repository: "widgets", problem: "Set the base branch.")]
        let given = try feature("Merge queue", in: report(queues: unset) { $0.leadStartsMergeQueue = true })
        XCTAssertTrue(given.state.hasPrefix("widgets: Set the base branch."), given.state)
        XCTAssertTrue(given.state.contains("to no effect"), given.state)
        XCTAssertNotNil(given.step)
        XCTAssertFalse(try feature("Merge queue", in: report(queues: unset)).state.contains("to no effect"))
        XCTAssertNil(try feature("Merge queue", in: report { $0.leadStartsMergeQueue = true }).step)
        let signedOut = try feature("Merge queue", in: report(tools: InstallTools(gitHub: .signedOut)) { $0.leadStartsMergeQueue = true })
        XCTAssertEqual(signedOut.step, "GitHub first.")
        XCTAssertTrue(signedOut.state.contains("to no effect"), signedOut.state)
        let mixed = try feature("Merge queue", in: report(queues: unset + [.init(repository: "app", problem: nil)]) { $0.leadStartsMergeQueue = true })
        XCTAssertTrue(mixed.state.hasPrefix("its settings are ready for app. widgets: Set"), mixed.state)
        XCTAssertFalse(mixed.state.contains("to no effect"), mixed.state)
        XCTAssertTrue(try XCTUnwrap(feature("Merge queue", in: report { $0.team = false }).step).hasPrefix("the Lead and team first"))
    }

    /// Files Nirux won't write, and tasks that only ride trains: the step isn't the usual one.
    func testWhatHoldsASettingBackIsSaid() throws {
        let stuck = report(queues: [.init(repository: "widgets", problem: "Update Nirux.")], defaultsProblem: "It is a link.", boardProblem: "Update Nirux.")
        XCTAssertTrue(stuck.text.contains("may not be the user's: It is a link."), stuck.text)
        let queue = try feature("Merge queue", in: stuck)
        XCTAssertEqual(queue.state, "Update Nirux.")
        XCTAssertTrue(try XCTUnwrap(queue.step).hasPrefix("the file first"), queue.step ?? "")
        let squash = SetupReport.Queue(repository: "widgets", problem: nil, trainProblem: "No train.")
        let refused = report(queues: [squash]) { $0.tasksQueuePullRequests = true }
        XCTAssertTrue(try feature("What agents may do alone", in: refused).state.contains("queue their own pull request (to no effect: No train.)"))
        let served = report(queues: [squash, .init(repository: "app", problem: nil)]) { $0.tasksQueuePullRequests = true }
        XCTAssertFalse(try feature("What agents may do alone", in: served).state.contains("to no effect"))
    }

    /// General takes what no other space claims: no Lead, no merge queue, no step that leads to a switch it doesn't have.
    func testGeneralSendsToASpaceOfItsOwn() throws {
        let general = report(in: WorkspaceProfile.defaultID)
        XCTAssertFalse(general.features.contains { $0.name == "Merge queue" })
        XCTAssertTrue(try XCTUnwrap(feature("Lead and team", in: general).step).hasPrefix("a space for the repository"))
        let rights = try feature("What agents may do alone", in: general).state
        XCTAssertTrue(rights.hasPrefix("tasks may manage spaces; Claude Code starts in"), rights)
    }

    func testThePlanLimitSwitchNamesWhatItStillNeeds() throws {
        let name = "Going on with the other agent at a plan limit"
        let both = AgentCLIAvailability(claudePath: "/bin/claude", codexPath: "/bin/codex")
        var reading = PersistedSettings()
        reading.showClaudeUsageLimits = true
        XCTAssertNil(try feature(name, in: report(agents: both, settings: reading) { $0.continueAtPlanLimit = true }).step)
        XCTAssertEqual(try feature(name, in: report(agents: both, settings: reading) { $0.quotaContinuityMode = .ask }).state, "asks the user first.")
        let alone = try feature(name, in: report { $0.continueAtPlanLimit = true })
        XCTAssertEqual(alone.state, "on, to no effect yet.")
        XCTAssertEqual(
            alone.step, "install both Claude Code and Codex, then Settings › Agents › Show plan usage limits in the title bar."
        )
    }

    /// An agent reads it: no address, no variable's value.
    func testItKeepsTheServersAddressAndTheVariablesToItself() {
        var settings = PersistedSettings()
        settings.cloudServer = "https://cloud.example.com"
        let text = report(settings: settings, phone: .waits(.pairing)) { $0.environment = [.init(name: "API_KEY", value: "hunter2")] }.text
        XCTAssertTrue(text.contains("a server is set"), text)
        for hidden in ["cloud.example.com", "API_KEY", "hunter2"] { XCTAssertFalse(text.contains(hidden), hidden) }
    }

    /// Each share says what it sends, on or off, and counts for the server it was turned on for only.
    func testWhatLeavesTheMacIsSaid() throws {
        let name = "What leaves this Mac for their server"
        XCTAssertFalse(report().features.contains { $0.name == name }, "no server")
        var settings = PersistedSettings()
        settings.cloudServer = "https://cloud.example.com"
        (settings.phonesStartOn, settings.copiesLeftOn) = ("https://cloud.example.com", "https://old.example.com")
        let state = try feature(name, in: report(settings: settings) { $0.cloudAgentProfiles = true }).state
        for line in [
            "“Show tasks in Nirux Cloud” (off): \(SpaceDefaults.cloudSharing)", "“Show agent profiles on iPhone” (off): Promoted agents’ names",
            "“Show Lead card on iPhone” (off): ", "“Share Lead thread…” (on): The Lead’s new replies",
            "In Settings › Nirux Cloud: “Let paired iPhones start sessions” (on): ",
            "“Leave a copy of each session on the server” (off): Whole conversations, secrets the agent read included",
            "“Share live agent text from this Mac” (off): ",
        ] { XCTAssertTrue(state.contains(line), "\(line) in \(state)") }
        settings.showsAllSpacesInCloud = true
        let shared = report(settings: settings, phone: .init(isPaired: true)) { $0.cloudAgentProfiles = true }
        XCTAssertTrue(try feature(name, in: shared).state.contains("“Show agent profiles on iPhone” (on)"))
        XCTAssertNil(try feature("iPhone and Nirux Cloud", in: shared).step)
    }
}
