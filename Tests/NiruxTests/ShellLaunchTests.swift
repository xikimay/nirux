import XCTest
@testable import Nirux

/// An agent launched as the command of its terminal's shell
/// (ColumnState+ShellLaunch.swift): nothing is typed. Each shell reads its
/// startup files from a home folder of the test's own, zsh's and bash's alike.
@MainActor
final class ShellLaunchTests: XCTestCase {
    /// One per test: XCTest makes a test case instance per test method.
    private nonisolated let home = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-shell-launch-\(UUID().uuidString)")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func file(_ name: String) -> String {
        (try? String(contentsOf: home.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    /// Writes "ran", then runs as `claude` until the shell hangs up.
    private var agent: String { "echo ran > '\(home.path)/ran'; (exec -a claude /bin/cat > /dev/null)" }

    /// A terminal whose shells run `zsh` (or `bash`) at their start.
    private func column(zsh: String = "", bash: String = "") throws -> ColumnState {
        for (file, code) in [(".zshrc", zsh), (".bash_profile", bash)] {
            try (code + "\n").write(to: home.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let column = ColumnState(cwd: home.path, environment: ["HOME": home.path, "ZDOTDIR": home.path])
        addTeardownBlock { @MainActor in column.pty?.hangUp() }
        return column
    }

    /// A launch longer than line mode keeps of a line, behind a slow startup,
    /// runs as its first shell's command: nothing is typed.
    func testALaunchRunsAsTheShellsCommand() throws {
        let column = try column(zsh: "sleep 1", bash: "sleep 1")
        column.launch(": \(String(repeating: "x", count: PtySession.inputQueueBytes + 200)); \(agent)", agent: .claude)
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
        XCTAssertEqual(column.pty?.lastInputAt, 0, "nothing typed")
    }

    /// A question of the startup files is asked on screen and gets the
    /// user's answer, not the launch; the agent starts after it.
    func testAStartupQuestionGetsTheUsersAnswer() throws {
        let question = "read -r answer; printf %s \"$answer\" > \"$HOME/answered\""
        let column = try column(zsh: question, bash: question)
        column.launch(agent, agent: .claude)
        waitUntil("the shell started") { column.pty?.shellPID != nil }
        XCTAssertEqual(column.shellLaunch?.didNotStart, false, "it waits for the startup")
        column.pty?.sendRaw("yes\n")
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(file("answered"), "yes")
    }

    /// A launch that ends at the shell's own prompt without its agent says
    /// so; Start again runs it once more.
    func testALaunchWhoseAgentDoesNotStartSaysSo() throws {
        let column = try column()
        let installed = home.appendingPathComponent("installed").path
        column.launch("[ -e '\(installed)' ] && { \(agent); }", agent: .claude)
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        FileManager.default.createFile(atPath: installed, contents: nil)
        let launch = try XCTUnwrap(column.shellLaunch)
        column.launch(launch.command, agent: launch.agent)
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// The row stops saying the agent didn't start once one runs there,
    /// started by the user's hand.
    func testALaunchThatDidNotStartClearsWhenAnAgentRuns() throws {
        let column = try column()
        column.launch("false && { \(agent); }", agent: .claude)
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        column.pty?.sendRaw("\(agent)\n")
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A startup that ends the shell says the agent didn't start.
    func testAStartupThatEndsTheShellSaysTheAgentDidNotStart() throws {
        let column = try column(zsh: "exit", bash: "exit")
        column.launch(agent, agent: .claude)
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(column.pty?.hasExited, true)
        XCTAssertEqual(file("ran"), "")
    }

    /// When the agent exits, an interactive shell takes the terminal.
    func testAShellTakesTheTerminalWhenTheAgentExits() throws {
        let column = try column()
        column.launch("(exec -a claude /bin/sleep 1)", agent: .claude)
        waitUntil("the agent ran") { column.shellLaunch == nil }
        waitUntil("the user's shell took the terminal") {
            guard let pid = column.pty?.shellPID else { return false }
            let arguments = ProcessSnapshot.arguments(of: pid, maxArgs: 8)
            return !arguments.isEmpty && !arguments.contains("-c")
        }
        XCTAssertEqual(column.pty?.hasExited, false)
        XCTAssertNil(column.shellLaunch)
    }

    /// A startup that becomes another program (`exec tmux`) never reaches
    /// the launch: nothing is typed into that program, and the row says the
    /// agent didn't start.
    func testAStartupThatBecomesAnotherProgramSaysTheAgentDidNotStart() throws {
        let program = "exec /bin/cat > \"$HOME/received\""
        let column = try column(zsh: program, bash: program)
        column.launch(agent, agent: .claude)
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(file("received"), "")
        XCTAssertEqual(column.pty?.lastInputAt, 0)
    }

    /// The row of an agent that didn't start is red and offers Start again.
    func testTheRowOffersStartAgain() {
        let column = ColumnInfo(
            index: 0, processName: "zsh", abbreviatedCwd: "~/p", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: .idle, isEditor: false, editorFileName: nil,
            agentElapsedSeconds: nil, stuck: .didNotStart(agent: .claude)
        )
        let info = WorkspaceInfo(
            id: "ws", index: 0, title: "Fix the parser", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 1, focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false,
            columns: [column], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
            phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        XCTAssertEqual(info.cardState, .error)
        XCTAssertEqual(info.cardActions, [.startAgain(columnIndex: 0, agent: .claude)])
        let result = SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: 260, yOffset: 800).render()
        XCTAssertTrue(result.hitAreas.contains {
            if case .link(let url, _) = $0.region { return url == SidebarView.startAgainActionURL(workspaceIndex: 0, columnIndex: 0) }
            return false
        })
    }
}
