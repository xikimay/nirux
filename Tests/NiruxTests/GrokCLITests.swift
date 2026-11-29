import XCTest
@testable import Nirux

final class GrokCLITests: XCTestCase {
    func testOnlyInteractiveInvocationsAreRestorable() {
        for args in [["--single", "question"], ["--prompt-file=test"], ["-m", "custom", "usage", "--json"], ["agent", "stdio"], ["dashboard"]] {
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
        func resolve(_ rows: [[String: Any]]) throws -> String? {
            GrokCLI.sessionID(in: try JSONSerialization.data(withJSONObject: rows), process: instance)
        }
        XCTAssertEqual(try resolve([row(pid: 124), row(opened: "1970-01-01T00:00:01Z"), row()]), session)
        XCTAssertNil(try resolve([row(), row(id: UUID().uuidString)]))
        XCTAssertNil(try resolve([row(id: "--continue")]))
        XCTAssertNil(try resolve([row(pid: 124)]))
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
