import XCTest
@testable import Nirux

@MainActor
final class SetupToolFlowTests: XCTestCase {
    func testAnAgentReadsWhatItsSpaceHasSetUp() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.addWorkspace(title: "Task", cwd: harness.worktree, profileID: lead.space)
            let task = try XCTUnwrap(shell.workspaces.first { $0.title == "Task" })
            let agentUUID = try XCTUnwrap(task.columns.first?.agentUUID)
            @MainActor func read() throws -> String {
                let answer = try harness.callLeadTool(SetupTool.name, from: task, agentUUID: agentUUID)
                XCTAssertFalse(answer.isError, answer.text)
                return answer.text
            }

            let before = try read()
            XCTAssertTrue(before.contains("- Repository: repo."), before)
            XCTAssertTrue(before.contains("- Lead and team: on."), before)
            XCTAssertTrue(before.contains("- Merge queue: repo: The board isn’t configured yet"), before)
            XCTAssertTrue(before.contains("- The space's rules: none."), before)
            XCTAssertTrue(before.contains("- showCatchUp (Show finished turns after 15 minutes away): true, you may set false"), before)
            XCTAssertTrue(before.contains(AgentToolCLI.command(ChangeSetupTool.name)), before)

            let store = try XCTUnwrap(BoardConfigStore(spaceID: lead.space))
            let config = BoardConfig(repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"], postMergeWorkflow: .noWorkflow)
            if case .failure(let error) = store.save(entries: [.init(slot: .anchor(commonDir: harness.repo + "/.git"), config: config)]) {
                XCTFail(error.message)
            }
            let brief = try XCTUnwrap(SpaceBrief.ensureBriefFile(spaceID: lead.space, spaceName: "Tools"))
            XCTAssertTrue(try read().contains("- The space's rules: none."), "its template says nothing")
            try "Ship small.".write(to: brief, atomically: true, encoding: .utf8)
            let after = try read()
            XCTAssertTrue(after.contains("- Merge queue: its settings are ready for repo."), after)
            XCTAssertTrue(after.contains("- The space's rules: written"), after)

            // An agent asks why there is no Lead: the team's switch doesn't hold the answer back.
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.team = false }
            XCTAssertTrue(try read().contains("- Lead and team: off."))

            shell.addWorkspace(title: "Linked", cwd: harness.worktree, profileID: lead.space, startedOutsideNirux: true)
            let linked = try XCTUnwrap(shell.workspaces.first { $0.title == "Linked" })
            XCTAssertTrue(try harness.callLeadTool(SetupTool.name, from: linked, agentUUID: XCTUnwrap(linked.columns.first?.agentUUID)).isError)
        }
    }
}
