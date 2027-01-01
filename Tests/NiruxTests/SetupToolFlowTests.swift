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
            XCTAssertTrue(before.contains("- agentCirclingHint (Show “Stuck?” for repeated Claude failures): true, you may set false"), before)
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

    /// Set Up Nirux through a real shell, with an agent that has none of
    /// Nirux's tools: the command in its prompt, run as it reads, prints its
    /// space's setup. Pressed again, back to it while its agent runs there.
    func testAnAgentWithoutNiruxsToolsReadsItWithTheCommandInItsPrompt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            let space = shell.workspaceStore.createProfile(named: "Tools", anchors: [repository], select: true).id
            let grok = harness.root + "/grok", read = harness.root + "/read"
            try """
            #!/bin/zsh
            print -r -- "${@[-1]}" | sed -n '/ --agent-tool /,/^END$/p' | sed "s|^.* --agent-tool|'\(niruxExecutable())' --agent-tool|" > '\(read).sh'
            sh '\(read).sh' > '\(read).tmp' 2>&1
            mv '\(read).tmp' '\(read)'
            exec -a grok /bin/cat > /dev/null

            """.write(toFile: grok, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: grok)
            let launch = ShellSideEffects().runAgentLaunch
            shell.sideEffects.runAgentLaunch = { column, command, agent, setup, jobs, sessionID in
                launch(column, command.replacingOccurrences(of: "command grok ", with: "command '\(grok)' "), agent, setup, jobs, sessionID)
            }
            shell.setUpNirux(with: .grok, inSpace: space)
            harness.waitUntil("what its command printed") {
                for request in LeadChannel.takeRequests(stateDirectory: Persistence.stateDirectory) {
                    shell.handleLeadRequest(request) { text, isError in
                        LeadChannel.respond(.init(id: request.id, text: text, isError: isError), stateDirectory: Persistence.stateDirectory)
                    }
                }
                return FileManager.default.fileExists(atPath: read)
            }
            let printed = try String(contentsOfFile: read, encoding: .utf8)
            XCTAssertTrue(printed.hasPrefix("Nirux in the space “Tools”"), printed)

            shell.sideEffects.runAgentLaunch = { _, _, _, _, _, _ in }
            let session = try XCTUnwrap(shell.activeWorkspace), column = try XCTUnwrap(session.columns.first)
            let asked = try harness.callLeadTool(
                ChangeSetupTool.name, ["settings": ["claudeSandbox": true]], from: session, agentUUID: try XCTUnwrap(column.agentUUID)
            ).text
            XCTAssertTrue(asked.contains("Their answer isn’t brought to you: read_setup says"), asked)
            shell.addColumn()
            shell.addWorkspace(title: "Elsewhere", profileID: space)
            shell.setUpNirux(with: .grok, inSpace: space)
            XCTAssertIdentical(shell.activeWorkspace, session, "back to it")
            XCTAssertIdentical(session.columns[safe: session.focusedIndex], column)
            shell.setUpNirux(with: .grok, inSpace: space, snapshot: ProcessSnapshot(entries: []))
            XCTAssertEqual(shell.workspaces.filter { $0.title == session.title }.count, 1, "the process table unread")
            shell.setUpNirux(with: .grok, inSpace: WorkspaceProfile.defaultID)
            XCTAssertEqual(shell.activeWorkspace?.profileID, WorkspaceProfile.defaultID, "each space has its own")
            column.pty?.sendRaw(String(UnicodeScalar(4)))
            harness.waitUntil("its agent left") {
                column.startingAgent == nil && column.runningOrDeferredAgent(snapshot: ProcessSnapshot()) == nil
            }
            shell.setUpNirux(with: .grok, inSpace: space)
            XCTAssertEqual(shell.activeWorkspace?.title, "Set Up Nirux")
            XCTAssertNotIdentical(shell.activeWorkspace, session, "started afresh")
        }
    }
}
