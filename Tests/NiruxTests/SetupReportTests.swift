import XCTest
@testable import Nirux

final class SetupReportTests: XCTestCase {
    private func report(
        agents: AgentCLIAvailability = .init(claudePath: "/bin/claude"), tools: InstallTools = InstallTools(),
        settings: PersistedSettings = PersistedSettings(), queue problem: String? = nil, _ change: (inout SpaceDefaults) -> Void = { _ in }
    ) -> SetupReport {
        var defaults = SpaceDefaults()
        change(&defaults)
        return SetupReport(
            space: "Acme", isGeneral: false, repositories: ["widgets"],
            checklist: OnboardingChecklist(
                agents: agents, skills: .installed, hooks: AgentHooksStatus(claude: true, codex: true, installsHooks: true), tools: tools
            ),
            settings: settings, defaults: defaults, hasLead: true, keptAgents: [], queues: [.init(repository: "widgets", problem: problem)],
            hasRules: false
        )
    }

    private func feature(_ name: String, in report: SetupReport) throws -> SetupReport.Feature {
        try XCTUnwrap(report.features.first { $0.name == name })
    }

    /// The Lead's right to start a queue that has no settings does nothing: the answer says so.
    func testARightThatCantServeYetIsSaid() throws {
        let given = try feature("Merge queue", in: report(queue: "Set the base branch.") { $0.leadStartsMergeQueue = true })
        XCTAssertTrue(given.state.hasPrefix("widgets: Set the base branch."), given.state)
        XCTAssertTrue(given.state.contains("to no effect"), given.state)
        XCTAssertNotNil(given.step)
        XCTAssertFalse(try feature("Merge queue", in: report(queue: "Set the base branch.")).state.contains("to no effect"))
        XCTAssertNil(try feature("Merge queue", in: report { $0.leadStartsMergeQueue = true }).step)
        XCTAssertTrue(try XCTUnwrap(feature("Merge queue", in: report { $0.team = false }).step).hasPrefix("the Lead and team first"))
    }

    func testThePlanLimitSwitchNamesWhatItStillNeeds() throws {
        let name = "Going on with the other agent at a plan limit"
        let both = AgentCLIAvailability(claudePath: "/bin/claude", codexPath: "/bin/codex")
        var reading = PersistedSettings()
        reading.showClaudeUsageLimits = true
        XCTAssertNil(try feature(name, in: report(agents: both, settings: reading) { $0.continueAtPlanLimit = true }).step)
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
        let text = report(settings: settings) { $0.environment = [.init(name: "API_KEY", value: "hunter2")] }.text
        XCTAssertTrue(text.contains("a server is set"), text)
        for hidden in ["cloud.example.com", "API_KEY", "hunter2"] { XCTAssertFalse(text.contains(hidden), hidden) }
    }
}
