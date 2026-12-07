import Darwin
import XCTest
@testable import Nirux

/// A terminal's working directory is read live from its shell. Between
/// `forkpty` and the child's `chdir`, that is still Nirux's own: an editor
/// column opened then rooted its file picker in the checkout running the
/// tests (`SidebarPanelFlowTests.testEditorFilePicker` on a slow runner).
@MainActor
final class PtyChildCwdTests: XCTestCase {
    func testAShellReportsItsWorkingDirectoryOnlyOnceItHasExeced() throws {
        // A shell caught between `forkpty` and `chdir`: forked, never exec'd.
        var fd: Int32 = -1
        let forked = forkpty(&fd, nil, nil, nil)
        // `alarm` ends it should this process die before the defer runs.
        if forked == 0 { alarm(60); while true { pause() } }
        // Never past here with -1: kill(-1) signals every process we own.
        guard forked > 0 else { return XCTFail("forkpty failed: errno \(errno)") }
        defer {
            kill(forked, SIGKILL)
            waitpid(forked, nil, 0)
            close(fd)
        }
        XCTAssertNil(PtySession.cwd(ofExecedProcess: forked))

        // Once exec'd, the folder `start` gave it.
        let folder = try scratchStateFolder()
        let shell = PtySession()
        shell.start(shell: "/bin/sh", args: ["-c", "sleep 30"], cwd: folder)
        let deadline = Date().addingTimeInterval(10)
        while shell.childCwd == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(shell.childCwd, folder)
    }

    /// What a shell prints in escape sequences reaches Nirux, each one
    /// followed by more output: its title, its folder, an agent's status.
    func testTheSequencesInAShellsOutputReachTheirCallbacks() throws {
        let shell = PtySession()
        var title: String?
        var folder: String?
        var statuses: [AgentProgramStatus] = []
        shell.onTitleChanged = { title = $0 }
        shell.onCwdChanged = { folder = $0 }
        shell.onProgramStatus = { statuses.append($0) }
        let output = #"\033]0;nirux-title\007after the title\n\033]7;file://host/tmp/nirux-folder\007after the folder\n"#
            + #"\033]7501;state=done:app=codex\007after the status\n"#
        shell.start(shell: "/bin/sh", args: ["-c", "printf '\(output)'; sleep 5"], cwd: try scratchStateFolder())
        waitUntil("a title, a folder and a status; saw \(String(describing: title)), \(String(describing: folder)), \(statuses)") {
            title != nil && folder != nil && !statuses.isEmpty
        }
        XCTAssertEqual(title, "nirux-title")
        XCTAssertEqual(folder, "/tmp/nirux-folder")
        XCTAssertEqual(statuses, [AgentProgramStatus(state: .done, kind: nil, message: nil, agent: .codex)])
    }

    /// A scratch folder for a real shell, which NIRUX_STATE_DIR points at,
    /// like every test that starts one; both go back after the test.
    private func scratchStateFolder() throws -> String {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let previous = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", scratch.path, 1)
        addTeardownBlock {
            if let previous { setenv("NIRUX_STATE_DIR", previous, 1) } else { unsetenv("NIRUX_STATE_DIR") }
            try? FileManager.default.removeItem(at: scratch)
        }
        return try XCTUnwrap(scratch.path.realPath)
    }
}
