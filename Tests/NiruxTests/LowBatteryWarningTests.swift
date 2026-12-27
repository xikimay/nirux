import UserNotifications
import XCTest
@testable import Nirux

@MainActor
final class LowBatteryWarningTests: XCTestCase {
    func testItWarnsOnceADischargeWhileAgentsWork() {
        var warning = LowBatteryWarning()
        func due(_ charge: Int?, _ agents: Int = 1) -> Bool { warning.isDue(charge: charge, workingAgents: agents) }
        XCTAssertFalse(due(21))
        XCTAssertFalse(due(20, 0), "no one works")
        XCTAssertTrue(due(15))
        XCTAssertFalse(due(14))
        XCTAssertFalse(due(nil), "plugged in")
        XCTAssertTrue(due(18))
    }

    func testTheWarningCountsTheAgentsAndShowsOverNirux() throws {
        try UIFlowHarness.run { harness in
            let (shell, notifier) = (harness.shell, NiruxNotifier.shared)
            let (deliver, isAvailable) = (notifier.deliver, notifier.isAvailable)
            defer { (notifier.deliver, notifier.isAvailable) = (deliver, isAvailable) }
            var posted: [UNNotificationRequest] = []
            notifier.isAvailable = true
            notifier.deliver = { posted.append($0) }
            let claude = AgentStandIn()
            addTeardownBlock { claude.remove() }
            let task = try XCTUnwrap(shell.workspaces.first)
            task.addColumn(command: claude.command(), agentUUID: UUID().uuidString, cwd: harness.home)
            let pty = try XCTUnwrap(task.columns.last?.pty)
            harness.waitUntil("its claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance

            var charge: Int? = 12
            shell.sideEffects.batteryCharge = { charge }
            shell.warnOfLowBattery()
            XCTAssertEqual(posted.count, 0)
            _ = pty.applyAgentHook(AgentHookEvent(
                kind: .claude, name: .userPromptSubmit, sessionID: "s", emitterProcess: process, timestamp: Date().timeIntervalSince1970
            ), isUserFocused: false)
            shell.warnOfLowBattery()
            shell.warnOfLowBattery()
            XCTAssertEqual(posted.map(\.content.title), ["Battery at 12%: 1 agent is working"])
            XCTAssertEqual(posted.first.map { NiruxNotifier.presentation(overNirux: $0.identifier).contains(.banner) }, true)
            XCTAssertEqual(NiruxNotifier.presentation(overNirux: "another"), [])

            charge = nil
            shell.warnOfLowBattery()
            charge = 11
            shell.warnOfLowBattery()
            XCTAssertEqual(posted.count, 2)
        }
    }
}
