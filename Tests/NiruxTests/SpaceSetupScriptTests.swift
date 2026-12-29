import XCTest
@testable import Nirux

/// docs/design/projects.md, section 5: a repository's setup script, where it
/// lives, what is typed before the agent, and how its failure comes back.
final class SpaceSetupScriptTests: XCTestCase {
    private var stateDirectory: URL!

    override func setUpWithError() throws {
        stateDirectory = try temporaryFolder("nirux-setup")
    }

    private let web = SpaceAnchor(kind: .gitRepository(commonDir: "/code/web/.git"), name: "web")
    private let otherWeb = SpaceAnchor(kind: .gitRepository(commonDir: "/elsewhere/web/.git"), name: "web")

    /// One file per repository, in the space's folder: two repositories
    /// with the same name don't share one, and a renamed one keeps its own.
    func testEachRepositoryHasItsOwnScriptInTheSpaceFolder() throws {
        let url = try XCTUnwrap(SpaceSetupScript.url(spaceID: "s", anchor: web, stateDirectory: stateDirectory))
        XCTAssertEqual(url.deletingLastPathComponent().path, stateDirectory.appendingPathComponent("projects/s/setup").path)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("web-"), url.lastPathComponent)
        XCTAssertTrue(url.lastPathComponent.hasSuffix(".sh"))
        let other = try XCTUnwrap(SpaceSetupScript.url(spaceID: "s", anchor: otherWeb, stateDirectory: stateDirectory))
        XCTAssertNotEqual(url, other)

        try SpaceSetupScript.save("npm ci", to: url)
        var renamed = web
        renamed.name = "web-renamed"
        XCTAssertEqual(SpaceSetupScript.url(spaceID: "s", anchor: renamed, stateDirectory: stateDirectory), url)
        XCTAssertEqual(SpaceSetupScript.scriptToRun(spaceID: "s", anchor: renamed, stateDirectory: stateDirectory), url)
        XCTAssertNil(SpaceSetupScript.url(spaceID: "s", anchor: SpaceAnchor(kind: .unknown(.null), name: "x"), stateDirectory: stateDirectory))
        XCTAssertNil(SpaceSetupScript.url(spaceID: "../s", anchor: web, stateDirectory: stateDirectory))
    }

    /// Saved 0600 with a final newline; only comments removes it, and a
    /// script without commands never runs.
    func testOnlyAScriptWithCommandsIsKeptAndRun() throws {
        let url = try XCTUnwrap(SpaceSetupScript.url(spaceID: "s", anchor: web, stateDirectory: stateDirectory))
        XCTAssertNil(SpaceSetupScript.scriptToRun(spaceID: "s", anchor: web, stateDirectory: stateDirectory))
        XCTAssertFalse(SpaceSetupScript.hasCommands(SpaceSetupScript.template(anchorName: "web")))

        try SpaceSetupScript.save(SpaceSetupScript.template(anchorName: "web") + "npm ci", to: url)
        XCTAssertEqual(SpaceSetupScript.read(at: url), SpaceSetupScript.template(anchorName: "web") + "npm ci\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(SpaceSetupScript.scriptToRun(spaceID: "s", anchor: web, stateDirectory: stateDirectory), url)

        try SpaceSetupScript.save("# nothing left\n\n   \n", to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(SpaceSetupScript.scriptToRun(spaceID: "s", anchor: web, stateDirectory: stateDirectory))
    }

    /// `/bin/sh -e '<script>' </dev/null || '<Nirux>' --hook codex
    /// --setup-failed '<id>'; <agent>`: the agent starts whatever the
    /// script did.
    func testTheTypedLineRunsTheScriptThenTheAgent() {
        XCTAssertEqual(
            SpaceSetupScript.command(
                script: "/state/projects/s/setup/it's-1.sh", executable: "/Applications/Nirux.app/Contents/MacOS/Nirux",
                workspaceID: "W-1", then: "command claude --permission-mode plan"
            ),
            "/bin/sh -e '/state/projects/s/setup/it'\\''s-1.sh' </dev/null || '/Applications/Nirux.app/Contents/MacOS/Nirux' "
                + "'--hook' 'codex' '--setup-failed' 'W-1'; command claude --permission-mode plan"
        )
        XCTAssertEqual(
            SpaceSetupScript.command(script: "/s.sh", executable: nil, workspaceID: "W-1", then: nil),
            "/bin/sh -e '/s.sh' </dev/null"
        )
    }

    /// The typed line runs in the user's shell: the script fails at its
    /// first failing command, gets no input, the report runs, then the
    /// agent command, in that order.
    func testAFailingScriptReportsThenTheAgentStillStarts() throws {
        let script = stateDirectory.appendingPathComponent("fail.sh")
        try "echo setup\nread answer && echo \"read $answer\"\nfalse\necho after\n".write(to: script, atomically: true, encoding: .utf8)
        let report = stateDirectory.appendingPathComponent("report.sh")
        try "#!/bin/sh\necho \"report $*\"\n".write(to: report, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: report.path)
        let line = SpaceSetupScript.command(script: script.path, executable: report.path, workspaceID: "W-1", then: "echo agent")
        for shell in ["/bin/zsh", "/bin/bash", "/bin/sh"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-c", line]
            let output = Pipe()
            process.standardOutput = output
            // Something to read, which the script must not get.
            let input = Pipe()
            process.standardInput = input
            try input.fileHandleForWriting.write(contentsOf: Data("yes\n".utf8))
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(text, "setup\nreport --hook codex --setup-failed W-1\nagent\n", shell)
        }
    }

    /// Once per worktree: a later request that reuses it doesn't run the
    /// script again where an agent may be working.
    func testTheScriptRunsOncePerWorktree() throws {
        let repo = stateDirectory.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", repo]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        XCTAssertTrue(SpaceSetupScript.claimFirstRun(worktree: repo))
        XCTAssertFalse(SpaceSetupScript.claimFirstRun(worktree: repo))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/.git/" + SpaceSetupScript.markerName))
        XCTAssertFalse(SpaceSetupScript.claimFirstRun(worktree: stateDirectory.appendingPathComponent("not-a-repo").path))
    }

    /// A linked script never runs, so the editor doesn't edit it either
    /// (nor removes where the link points).
    @MainActor
    func testALinkedScriptIsShownButNeverChanged() throws {
        let url = try XCTUnwrap(SpaceSetupScript.url(spaceID: "s", anchor: web, stateDirectory: stateDirectory))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dotfile = stateDirectory.appendingPathComponent("dotfiles-setup.sh")
        try "npm ci\n".write(to: dotfile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: dotfile)
        XCTAssertNil(SpaceSetupScript.scriptToRun(spaceID: "s", anchor: web, stateDirectory: stateDirectory))

        let editor = SpaceFileEditorPane(source: .setupScript(url: url, anchorName: "web"), mode: .sheet)
        XCTAssertFalse(editor.isWritable)
        XCTAssertFalse(editor.saveButton.isEnabled)
        XCTAssertFalse(editor.save())
        XCTAssertEqual(try String(contentsOf: dotfile, encoding: .utf8), "npm ci\n")
    }

    /// A squad's other terminals wait while the script the first one runs lives: until its end, or until it is stopped.
    func testAnotherTerminalWaitsForTheScript() throws {
        func path(_ name: String) -> URL { stateDirectory.appendingPathComponent(name) }
        func start(_ line: String, printing output: Any = FileHandle.nullDevice) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-fc", line]
            process.standardOutput = output
            try process.run()
            return process
        }
        func setup(_ text: String, runningAt run: URL) throws -> Process {
            let script = path(run.lastPathComponent + ".sh")
            try text.write(to: script, atomically: true, encoding: .utf8)
            return try start(SpaceSetupScript.command(
                SpaceSetupScript.command(script: script.path, executable: nil, workspaceID: "W-1", then: nil), runningAt: run
            ))
        }
        let (go, ran) = (path("go"), path("ran")), waits = Pipe()
        let first = try setup("until [ -e \(go.path.shellQuoted) ]; do sleep 0.1; done\ntouch \(ran.path.shellQuoted)\nfalse", runningAt: path("setup's"))
        let other = try start(SpaceSetupScript.waiting(for: path("setup's")) + "; /bin/cat \(ran.path.shellQuoted)", printing: waits)
        XCTAssertFalse(waits.fileHandleForReading.availableData.isEmpty, "it says that it waits")
        try Data().write(to: go)
        other.waitUntilExit()
        XCTAssertEqual(other.terminationStatus, 0, "it started once the script had run")
        first.waitUntilExit()
        XCTAssertEqual(first.terminationStatus, 1, "the script's own")

        let stopped = try setup("exec sleep 1000", runningAt: path("stopped"))
        let next = try start(SpaceSetupScript.waiting(for: path("stopped")))
        let named = Date().addingTimeInterval(20)
        while (try? String(contentsOf: path("stopped"), encoding: .utf8))?.isEmpty != false, Date() < named { usleep(10_000) }
        let process = try XCTUnwrap(pid_t(String(contentsOf: path("stopped"), encoding: .utf8).trimmingCharacters(in: .newlines)))
        kill(process, SIGTERM)
        stopped.waitUntilExit()
        next.waitUntilExit()
        XCTAssertEqual(next.terminationReason, .exit)
    }

    /// Spelled as a hook for a rollback (an older Nirux reads a Codex
    /// payload and exits); anything else isn't the signal.
    func testOnlyTheExactSignalIsRecognized() {
        let nirux = "/Applications/Nirux.app/Contents/MacOS/Nirux"
        XCTAssertEqual(SetupFailureSignal.workspaceID(in: [nirux] + SetupFailureSignal.arguments(workspaceID: "ABC-123")), "ABC-123")
        XCTAssertEqual(CodingAgent(rawValue: SetupFailureSignal.arguments(workspaceID: "x")[1]), .codex)
        XCTAssertNil(SetupFailureSignal.workspaceID(in: [nirux, "--hook", "codex", "--setup-failed"]))
        XCTAssertNil(SetupFailureSignal.workspaceID(in: [nirux, "--hook", "codex", "--setup-failed", "ABC", "extra"]))
        XCTAssertNil(SetupFailureSignal.workspaceID(in: [nirux, "--hook", "claude", "--setup-failed", "ABC"]))
        XCTAssertNil(SetupFailureSignal.workspaceID(in: [nirux, "--hook", "codex", "--setup-failed", "../../x"]))
        XCTAssertNil(SetupFailureSignal.workspaceID(in: [nirux, "--hook", "codex", "--setup-failed", ""]))
    }
}
