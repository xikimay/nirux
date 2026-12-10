import XCTest
@testable import Nirux

final class GrokCLITests: XCTestCase {
    func testOnlyInteractiveInvocationsAreRestorable() {
        let utilities = [
            ["--single", "question"], ["-pquestion"], ["--resume", "--single", "question"], ["--prompt-file=test"],
            ["-m", "custom", "usage", "--json"], ["agent", "stdio"], ["dashboard"]
        ]
        for args in utilities {
            XCTAssertTrue(CodingAgent.grok.isHeadless(["grok"] + args), "\(args)")
        }
        for args in [[], ["--", "usage"], ["--model", "usage", "--", "--single"], ["-r", "previous"]] {
            XCTAssertFalse(CodingAgent.grok.isHeadless(["grok"] + args), "\(args)")
        }
    }

    func testModelListFromTheCLI() {
        let output = "You are not authenticated.\n\nDefault model: grok-4.6\n\nAvailable models:\n  * grok-4.6 (default)\n  - grok-4.5"
        XCTAssertEqual(GrokCLI.models(output).map(\.slug), ["grok-4.6", "grok-4.5"])
    }

    func testRestoreRequiresOneSessionRegisteredDuringThisProcess() throws {
        let session = "01940000-1111-7777-aaaa-111111111111"
        let instance = ProcessInstance(pid: 123, startedAt: 100)
        func row(pid: Int = 123, opened: String = "1970-01-01T00:01:40.123456Z", id: String = session) -> [String: Any] {
            ["pid": pid, "cwd": "/tmp/task", "opened_at": opened, "session_id": id]
        }
        func resolve(_ rows: [[String: Any]]) throws -> [String] {
            GrokCLI.sessionIDs(in: try JSONSerialization.data(withJSONObject: rows), process: instance)
        }
        XCTAssertEqual(try resolve([row(pid: 124), row(opened: "1970-01-01T00:00:01Z"), row()]), [session])
        let other = UUID().uuidString.lowercased()
        XCTAssertEqual(try resolve([row(), row(id: other)]), [session, other])
        XCTAssertEqual(try resolve([row(id: "--continue")]), [])
        XCTAssertEqual(try resolve([row(pid: 124)]), [])
    }

    @MainActor func testRestorePassesTheSavedSessionIDToGrokOutsidePATH() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let grok = GrokStandIn(in: harness.root)
            try grok.install()
            for file in [".zshrc", ".bash_profile"] {
                try "touch \"$HOME/startup-entered\"; read -r passphrase".write(to: grok.home.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            shell.changeSpaceDefaults(spaceID: space.id) { $0.environment = grok.environment }
            shell.sideEffects.taskExecutable = ShellSideEffects().taskExecutable
            shell.sideEffects.startRestoredAgent = ShellSideEffects().startRestoredAgent
            let session = UUID().uuidString.lowercased()
            let column = PersistedColumn(widthPreset: 1, cwd: harness.repo, columnType: .grok, webViewURL: nil,
                                         claudeLaunchMode: nil, codexLaunchMode: nil, agentModel: "test-model", grokSessionID: session)
            var state = shell.persistedState()
            let index = try XCTUnwrap(state.workspaces.firstIndex { $0.profileID == space.id })
            state.workspaces[index].columns = [column]
            XCTAssertTrue(Persistence.save(state))
            shell.restoreState()
            _ = shell.resumeAllDeferredAgents()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.profileID == space.id }?.columns.first)
            harness.waitUntil("Grok’s shell reached its startup prompt") {
                FileManager.default.fileExists(atPath: grok.home.appendingPathComponent("startup-entered").path)
            }
            XCTAssertEqual(restored.shellLaunch?.sessionID, session)
            let pastGrace = ProcessInfo.processInfo.systemUptime + SessionResumeState.launchGrace + 1
            XCTAssertEqual(shell.sessionResume.launchedSession(in: restored, now: pastGrace), session)
            try XCTUnwrap(restored.pty).sendRaw("open\r")
            harness.waitUntil("the installed Grok received the saved UUID and model") {
                (try? grok.arguments()) == ["--resume", session, "--model", "test-model"]
            }
        }
    }

    @MainActor func testSavedGrokColumnsResumeOnlyUniqueExactIDs() throws {
        try UIFlowHarness.run { harness in
            let id = UUID().uuidString.lowercased()
            let columns = [id, id.uppercased(), nil].map { sessionID in
                PersistedColumn(widthPreset: 1, cwd: harness.repo, columnType: .grok, webViewURL: nil,
                                claudeLaunchMode: nil, codexLaunchMode: nil, agentModel: "grok-4.6", grokSessionID: sessionID)
            }
            let workspace = PersistedWorkspace(id: "grok", title: "Grok tasks", cwd: harness.repo, columns: columns, focusedColumnIndex: 0)
            XCTAssertTrue(Persistence.save(PersistedState(workspaces: [workspace], activeWorkspaceIndex: 0)))
            harness.shell.restoreState()
            let saved = try XCTUnwrap(harness.shell.persistedState().workspaces.first { $0.id == "grok" })
            XCTAssertEqual(saved.columns.first?.grokSessionID, id)
            XCTAssertTrue(harness.shell.resumeAllDeferredAgents())
            XCTAssertEqual(harness.restoredAgentLaunches, [
                "command grok --resume '\(id)' --model 'grok-4.6'", "command grok --model 'grok-4.6'", "command grok --model 'grok-4.6'"
            ])
        }
    }
}
