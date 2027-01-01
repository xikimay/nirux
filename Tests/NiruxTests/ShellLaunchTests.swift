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

    /// A terminal whose shells run `code` at their start, zsh's and bash's.
    private func column(startup code: String = "") throws -> ColumnState {
        for file in [".zshrc", ".bash_profile"] {
            try (code + "\n").write(to: home.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let column = ColumnState(cwd: home.path, environment: ["HOME": home.path, "ZDOTDIR": home.path])
        addTeardownBlock { @MainActor in column.pty?.hangUp() }
        return column
    }

    private func shellIsAtItsOwnPrompt(_ column: ColumnState) -> Bool {
        guard let pid = column.pty?.shellPID else { return false }
        let arguments = ProcessSnapshot.arguments(of: pid, maxArgs: 8)
        return !arguments.isEmpty && !arguments.contains("-c")
    }

    /// A launch longer than line mode keeps of a line, behind a slow startup,
    /// runs as its first shell's command.
    func testALaunchRunsAsTheShellsCommand() throws {
        let column = try column(startup: "sleep 1")
        column.launch(": \(String(repeating: "x", count: PtySession.inputQueueBytes + 200)); \(agent)", agent: .claude)
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A question of the startup files is asked on screen: past the
    /// deadline the launch says it waits on them, then gets the user's
    /// answer, not the launch; the agent starts after it.
    func testAStartupQuestionWaitsOnTheUserAndSaysSo() throws {
        let column = try column(startup: "echo asked > \"$HOME/asked\"; read -r answer; printf %s \"$answer\" > \"$HOME/answered\"")
        column.launch(agent, agent: .claude, startupDeadline: 0.5)
        waitUntil("the launch says it waits on the startup") { column.shellLaunch?.waitsOnStartup(at: ProcessInfo.processInfo.systemUptime) == true }
        waitUntil("the startup asks") { self.file("asked") == "asked\n" }
        XCTAssertEqual(column.shellLaunch?.stuckState, .waitsOnStartup(agent: .claude))
        column.pty?.sendRaw("yes\n")
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(file("answered"), "yes")
    }

    /// A setup script past the startup files is no startup wait.
    func testASetupScriptIsNoStartupWait() throws {
        let column = try column()
        column.launch(agent, agent: .claude, setup: "sleep 2", startupDeadline: 0.5)
        waitUntil("the command began") { column.shellLaunch?.reachedCommand == true }
        XCTAssertEqual(column.shellLaunch?.waitsOnStartup(at: ProcessInfo.processInfo.systemUptime), false)
        waitUntil("the agent runs") { column.shellLaunch == nil }
    }

    /// A launch that ends at the shell's own prompt without its agent says
    /// so; Start again runs it once more, without the setup script that
    /// already ran.
    func testALaunchWhoseAgentDoesNotStartSaysSoAndStartsAgainWithoutItsSetup() throws {
        let column = try column()
        let installed = home.appendingPathComponent("installed").path
        column.launch("[ -e '\(installed)' ] && { \(agent); }", agent: .claude, setup: "echo set >> \"$HOME/setup\"")
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        FileManager.default.createFile(atPath: installed, contents: nil)
        let launch = try XCTUnwrap(column.shellLaunch)
        column.launch(launch.command, agent: launch.agent, setup: launch.setupAgain)
        waitUntil("the agent runs") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 1)
        XCTAssertEqual(file("setup"), "set\n")
    }

    /// The command begins and ends between two looks at it, here while the
    /// processes are read: its setup script ran all the same.
    func testASetupScriptThatRanBetweenTwoLooksDoesNotRunAgain() throws {
        let column = try column(startup: "while [ ! -e \"$HOME/go\" ]; do sleep 0.01; done")
        column.readsProcesses = {
            FileManager.default.createFile(atPath: self.home.appendingPathComponent("go").path, contents: nil)
            waitUntil("the command is over") { self.shellIsAtItsOwnPrompt(column) }
            return ProcessSnapshot()
        }
        column.launch("false", agent: .claude, setup: "echo set >> \"$HOME/setup\"")
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(file("setup"), "set\n")
        XCTAssertNil(column.shellLaunch?.setupAgain)
    }

    func testASetupScriptThatEndsTheShellDoesNotRunAgain() throws {
        let column = try column()
        column.launch(agent, agent: .claude, setup: "echo set >> \"$HOME/setup\"; exit 1")
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(file("setup"), "set\n")
        XCTAssertNil(column.shellLaunch?.setupAgain)
    }

    /// The row stops saying the agent didn't start once one runs there,
    /// started by the user's hand.
    func testALaunchThatDidNotStartClearsWhenAnAgentRuns() throws {
        let column = try column()
        column.launch("false && { \(agent); }", agent: .claude)
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(column.shellLaunch?.notStarted, .backAtPrompt)
        column.readsProcesses = {
            XCTFail("a failed launch sampled its own process table")
            return ProcessSnapshot()
        }
        column.pty?.sendRaw("\(agent)\n")
        waitUntil("the shared refresh sees the manual start") {
            column.refreshFailedLaunch(snapshot: ProcessSnapshot(), now: ProcessInfo.processInfo.systemUptime)
            return self.file("ran") == "ran\n" && column.shellLaunch == nil
        }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// An agent that ends in its first seconds (a bad flag, a crash) didn't start.
    func testAnAgentThatEndsAtOnceDidNotStart() throws {
        let column = try column()
        column.launch("(exec -a claude /bin/sleep 1)", agent: .claude)
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
    }

    /// As a bash hung up while it starts: it comes to its prompt all the same.
    func testARestartHangsUpAgainAShellThatMissedIt() throws {
        XCTAssertEqual(try hangUpsOfARestart(missing: 1), "xx")
        waitUntil("the agent runs") { self.file("ran") == "ran\n" }
    }

    /// Another would cut its exit trap short, or start it over. A bash runs it
    /// in the terminal's modes of its prompt, or of a program that died there.
    func testARestartLeavesAShellThatIsEndingToEnd() throws {
        for front in ["startup", "prompt", "program"] {
            XCTAssertEqual(try hangUpsOfARestart(at: front, missing: 0, endingFor: 3), "x", front)
        }
    }

    /// As one whose own trap keeps it open, and would run each time.
    func testARestartHangsUpAShellThatStaysTwiceInAll() throws {
        XCTAssertEqual(try hangUpsOfARestart(missing: 2), "xx")
    }

    /// The hang-ups a stand-in for the shell got until the restart was over: it
    /// comes to its prompt at each it ignores, then takes `seconds` to end.
    private func hangUpsOfARestart(at front: String = "startup", missing missed: Int, endingFor seconds: Int = 0) throws -> String {
        for file in ["hangups", "ready"] { try? FileManager.default.removeItem(at: home.appendingPathComponent(file)) }
        let column = try column()
        let shell = #"""
            use POSIX;
            my ($home, $front, $missed, $seconds) = @ARGV;
            my $program = 0;
            sub note { open(my $file, ">>", "$home/$_[0]"); print $file "x" }
            sub prompt { my $tty = POSIX::Termios->new; $tty->getattr(0); $tty->setlflag($tty->getlflag & ~ICANON); $tty->setattr(0, TCSANOW) }
            $SIG{TTOU} = $SIG{CHLD} = "IGNORE";
            $SIG{HUP} = sub { kill("KILL", $program) if $program; prompt() if $missed-- > 0; note("hangups") };
            if ($front eq "program" && !($program = fork)) { setpgid(0, 0); tcsetpgrp(0, $$); prompt(); note("ready"); sleep 60; exit }
            prompt() if $front eq "prompt";
            note("ready") if !$program;
            select(undef, undef, undef, 0.1) while $missed >= 0;
            my $end = time + $seconds;
            select(undef, undef, undef, 0.1) while time < $end;
            """#
        column.runAsShellCommand(
            "exec /usr/bin/perl -e \(shell.shellQuoted) \(home.path.shellQuoted) \(front) \(missed) \(seconds)", waitingFor: .allDescendants
        )
        waitUntil("its shell waits") { self.file("ready") == "x" }
        column.runAsShellCommand(agent, waitingFor: .allDescendants)
        waitUntil("the restart is over", timeout: NiruxShellView.exitTimeout + 20) { !column.isRestartingShell }
        return file("hangups")
    }

    /// A startup that ends the shell says the agent didn't start, and Start
    /// again keeps the setup script, which never ran.
    func testAStartupThatEndsTheShellSaysTheAgentDidNotStart() throws {
        let column = try column(startup: "exit")
        column.launch(agent, agent: .claude, setup: "echo set >> \"$HOME/setup\"")
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(column.shellLaunch?.setupAgain, "echo set >> \"$HOME/setup\"")
        XCTAssertEqual(file("ran") + file("setup"), "")
    }

    func testAnInterruptedStartupLeavesTheUsersShell() throws {
        let column = try column(startup: """
            if [ ! -f "$HOME/startup" ]; then
                trap 'echo interrupted > "$HOME/startup"; exit 130' INT
                stty -a > "$HOME/tty"
                echo ready > "$HOME/startup"
                read -r answer
            fi
            """)
        let pty = try XCTUnwrap(column.pty)
        column.launch(agent, agent: .claude)
        func terminalState() -> String {
            let args = pty.shellPID.map { ProcessSnapshot.arguments(of: $0, maxArgs: 4) } ?? []
            let trap = file("startup").trimmingCharacters(in: .newlines)
            let tty = file("tty").split(whereSeparator: \.isNewline).joined(separator: " ")
            return "trap=\(trap), pid=\(String(describing: pty.shellPID)), args=\(args), exited=\(pty.hasExited), "
                + "didNotStart=\(String(describing: column.shellLaunch?.didNotStart)), ran=\(!file("ran").isEmpty), tty=\(tty)"
        }
        guard waitUntil("the startup installed its interrupt trap (\(terminalState()))", { self.file("startup") == "ready\n" }) else { return }
        let launchPID = try XCTUnwrap(pty.shellPID)
        pty.sendRaw("\u{3}")
        guard waitUntil("the user's shell to replace launch PID \(launchPID) (\(terminalState()))", {
            pty.shellPID != launchPID && self.shellIsAtItsOwnPrompt(column)
        }) else { return }
        pty.sendRaw("echo yes > \"$HOME/answered\"\n")
        waitUntil("the user's shell to execute a command (\(terminalState()))") { self.file("answered") == "yes\n" }
        XCTAssertEqual(column.shellLaunch?.didNotStart, true)
        XCTAssertEqual(file("ran"), "")
    }

    /// When the agent exits, an interactive shell takes the terminal.
    func testAShellTakesTheTerminalWhenTheAgentExits() throws {
        let column = try column()
        column.launch("(exec -a claude /bin/sleep 4)", agent: .claude)
        waitUntil("the agent ran") { column.shellLaunch == nil }
        waitUntil("the user's shell took the terminal") { self.shellIsAtItsOwnPrompt(column) }
        XCTAssertEqual(column.pty?.hasExited, false)
    }

    /// A startup that becomes another program (`exec tmux`) never reaches
    /// the launch: the row says the agent didn't start.
    func testAStartupThatBecomesAnotherProgramSaysTheAgentDidNotStart() throws {
        let column = try column(startup: "exec /bin/cat > /dev/null")
        let pty = try XCTUnwrap(column.pty)
        var sampledBeforeExec = false
        column.readsProcesses = {
            guard let pid = pty.shellPID else { return ProcessSnapshot(entries: []) }
            sampledBeforeExec = true
            return ProcessSnapshot(entries: [
                .init(pid: pid, parentPID: getpid(), processGroupID: pid, terminalForegroundProcessGroupID: pid,
                      name: "Nirux", startedAt: 0, arguments: ["Nirux"], hasExecuted: false)
            ])
        }
        column.launch(agent, agent: .claude)
        waitUntil("the launch sampled its forked child") { sampledBeforeExec }
        XCTAssertEqual(column.shellLaunch?.didNotStart, false)
        column.readsProcesses = { ProcessSnapshot() }
        waitUntil("the launch said it didn't start") { column.shellLaunch?.didNotStart == true }
        XCTAssertEqual(file("ran"), "")
    }

    /// A dropped file's path and the merge queue's journal leave plain words
    /// unquoted: a quote or a `;` that shares a `Character` with another
    /// scalar makes neither of them plain.
    func testAWordLeftPlainHoldsNothingTheShellReads() throws {
        for word in ["/tmp/a.b-c_1", "a'\u{301} b", "a'\u{300} b", "a'\u{20DD} b", "a'\u{FE0F} b", "a'\u{200D} b", "\u{D4E};b"] {
            for quoted in [ColumnState.shellEscape(word), GitHubCLIQueueClient.shellQuoted(word)] {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "printf '%s|' " + quoted]
                process.standardOutput = output
                try process.run()
                XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(), Data((word + "|").utf8), quoted)
            }
        }
        XCTAssertEqual(ColumnState.shellEscape("/tmp/été-1"), "/tmp/été-1")
    }

    /// The terminal acts on a control character before the shell reads the
    /// quotes around it: none is typed, even at the cost of the path.
    func testADroppedFilesControlCharactersAreNotTyped() {
        for scalar in (0...0x9F).compactMap(Unicode.Scalar.init) where !(0x20..<0x7F).contains(scalar.value) {
            XCTAssertEqual(ColumnState.shellEscape("/tmp/a\(scalar)b"), "/tmp/ab")
            XCTAssertEqual(ColumnState.shellEscape("/tmp/a\(scalar) b"), "'/tmp/a b'")
        }
    }

    /// direnv's hook, which runs before a prompt, runs before the agent.
    func testDirenvsHookRunsBeforeTheAgent() throws {
        let column = try column(startup: "_direnv_hook() { echo hooked > \"$HOME/hooked\"; }")
        column.launch(agent, agent: .claude)
        waitUntil("the agent runs") { column.shellLaunch == nil }
        XCTAssertEqual(file("hooked"), "hooked\n")
    }

    /// tcsh takes `-l` only: zsh runs the command, then tcsh takes the terminal.
    func testATcshUsersCommandRunsThenTheirShell() throws {
        let line = ColumnState.commandShell("echo ran > \"$HOME/ran\"", userShell: "/bin/tcsh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: line.program)
        process.arguments = line.arguments
        process.environment = ["HOME": home.path, "ZDOTDIR": home.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, printed)
        XCTAssertEqual(file("ran"), "ran\n")
    }

    /// A shell alone at its prompt may be started again: a helper on a
    /// terminal of its own (zsh-async's zpty worker) is no job of the user's;
    /// a job on its terminal is, and an empty process-table read never says alone.
    func testOnlyAJobOnTheTerminalKeepsItsShell() throws {
        let column = try column()
        column.launch("false", agent: .claude)
        waitUntil("the shell is at its own prompt") { column.shellLaunch?.didNotStart == true }
        let pty = try XCTUnwrap(column.pty)
        let shellPID = try XCTUnwrap(pty.shellPID)
        pty.sendRaw("set +m; /usr/bin/perl -MPOSIX -e 'POSIX::setsid() or die; sleep 120' &\n")
        func detachedHelper() -> ProcessInstance? {
            let snapshot = ProcessSnapshot()
            return snapshot.tree(of: shellPID).first { $0.name == "perl" && snapshot.terminalDevice(of: $0.process.pid) == nil }?.process
        }
        waitUntil("the helper runs on no terminal") { detachedHelper() != nil }
        let helper = try XCTUnwrap(detachedHelper())
        defer { if ProcessInstance.running(pid: helper.pid) == helper { kill(helper.pid, SIGTERM) } }
        XCTAssertTrue(NiruxShellView.shellIsAlone(pty, snapshot: ProcessSnapshot()))
        XCTAssertFalse(NiruxShellView.shellIsAlone(pty, snapshot: ProcessSnapshot { _, _ in EPERM }))
        pty.sendRaw("sleep 120 & shell_job=$!\n")
        waitUntil("the job runs") { ProcessSnapshot().tree(of: shellPID).contains { $0.name == "sleep" } }
        XCTAssertFalse(NiruxShellView.shellIsAlone(pty, snapshot: ProcessSnapshot()))
        pty.sendRaw("kill \"$shell_job\"\n")
        waitUntil("the job ended") { NiruxShellView.shellIsAlone(pty, snapshot: ProcessSnapshot()) }
        column.launch(agent, agent: .claude, waitingFor: .onTerminal)
        waitUntil("started again past the helper") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(ProcessInstance.running(pid: helper.pid), helper)
    }

    /// The row of an agent that didn't start is red and offers Start again;
    /// one still in its shell's startup offers Show.
    func testTheRowOffersStartAgainOrShow() {
        func info(_ stuck: SidebarStuckState) -> WorkspaceInfo {
            let column = ColumnInfo(
                index: 0, processName: "zsh", abbreviatedCwd: "~/p", isFocused: false, isWebView: false,
                webTitle: nil, terminalTitle: nil, agentStatus: .idle, isEditor: false, editorFileName: nil,
                agentElapsedSeconds: nil, stuck: stuck
            )
            return WorkspaceInfo(
                id: "ws", index: 0, title: "Fix the parser", profileID: WorkspaceProfile.defaultID, isInactive: false,
                columnCount: 1, focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false,
                columns: [column], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
                phase: .active, lastSummary: nil, lastActivityAt: nil
            )
        }
        let didNotStart = info(.didNotStart(agent: .claude))
        XCTAssertEqual(didNotStart.cardState, .error)
        XCTAssertEqual(didNotStart.choices.map(\.action), [.startAgain(columnIndex: 0)])
        let waits = info(.waitsOnStartup(agent: .claude))
        XCTAssertFalse(SidebarStuckState.waitsOnStartup(agent: .claude).isFailure, "it waits on the user")
        XCTAssertEqual(waits.choices.map(\.action), [.showStartup(columnIndex: 0)])
    }
}
