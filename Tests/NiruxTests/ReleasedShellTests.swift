import Darwin
import XCTest
@testable import Nirux

/// The shell of a terminal released while it runs is still Nirux's child:
/// left unreaped, it counts against the user's process limit until Nirux
/// quits.
@MainActor
final class ReleasedShellTests: XCTestCase {
    func testAClosedTaskAndAClosedWindowLeaveNoChild() throws {
        let before = UIFlowHarness.childProcesses()
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "closing", cwd: harness.repo, activate: false)
            harness.waitForShells(of: shell.workspaces)
            let closed = try XCTUnwrap(shell.workspaces.first { $0.title == "closing" }?.columns.first?.pty?.shellPID)
            XCTAssertTrue(UIFlowHarness.childProcesses().contains(closed))

            // From the run loop, as a click closes it: its pool drains there.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let index = shell.workspaces.firstIndex(where: { $0.title == "closing" }) else { return }
                    shell.closeWorkspace(at: index)
                }
            }
            harness.waitUntil("the closed task's shell reaped") { !UIFlowHarness.childProcesses().contains(closed) }
        }
        waitUntil("no child left by the window; left \(UIFlowHarness.childProcesses().subtracting(before).count)") {
            UIFlowHarness.childProcesses().isSubset(of: before)
        }
    }

    func testAShellThatIgnoresItsSignalsHoldsNothingUpAndIsReapedOnceItEnds() throws {
        let scratch = try scratchStateFolder()
        let ready = scratch + "/ready"
        var pty: PtySession? = PtySession()
        pty?.start(shell: "/bin/sh", args: ["-c", "trap '' HUP TERM; : > '\(ready)'; exec sleep 60"], cwd: scratch)
        let pid = try XCTUnwrap(pty?.shellPID)
        waitUntil("the signals ignored") { FileManager.default.fileExists(atPath: ready) }

        pty = nil
        XCTAssertNotNil(ProcessInstance.running(pid: pid), "the release waited for the shell's end")
        kill(pid, SIGKILL)
        waitUntil("the shell reaped") { !UIFlowHarness.childProcesses().contains(pid) }
    }

    func testAShellThatEndedJustBeforeItsTerminalWasReleasedIsReaped() throws {
        let scratch = try scratchStateFolder()
        var pty: PtySession? = PtySession()
        pty?.start(shell: "/bin/sh", args: ["-c", "exec sleep 60"], cwd: scratch)
        let pid = try XCTUnwrap(pty?.shellPID)
        kill(pid, SIGKILL)
        // Waits for its end without reaping it, nor turning the run loop that tells the terminal.
        var end = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(pid), &end, WEXITED | WNOWAIT), 0)

        pty = nil
        waitUntil("the shell reaped") { !UIFlowHarness.childProcesses().contains(pid) }
    }

    private func scratchStateFolder() throws -> String {
        let scratch = try temporaryFolder("nirux-released-shell").path
        useStateFolder(scratch)
        return scratch
    }
}
