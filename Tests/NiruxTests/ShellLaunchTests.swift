import XCTest
@testable import Nirux

/// An agent's launch line typed into a new terminal's shell
/// (ColumnState+ShellLaunch.swift). Each shell reads its startup files from
/// a home folder of the test's own, zsh's and bash's alike.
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

    /// Longer than the terminal's line mode keeps of a line: only its start
    /// would arrive, without its Return. `then` runs after it.
    private func longLine(then command: String) -> String {
        ": \(String(repeating: "x", count: PtySession.inputQueueBytes + 200)); \(command)"
    }

    /// Writes "ran", then stays in front until the shell hangs up.
    private var launch: String { longLine(then: "/bin/echo ran > '\(home.path)/ran'; /bin/cat > /dev/null") }

    /// A terminal whose shells run `zsh` (or `bash`) at their start; `firstOnly`: its first shell only.
    private func column(zsh: String = "", bash: String = "", firstOnly: Bool = false) throws -> ColumnState {
        for (file, code) in [(".zshrc", zsh), (".bash_profile", bash)] {
            let startup = firstOnly ? "if [ ! -e \"$HOME/first\" ]; then : > \"$HOME/first\"; \(code); fi\n" : code + "\n"
            try startup.write(to: home.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let column = ColumnState(cwd: home.path, environment: ["HOME": home.path, "ZDOTDIR": home.path])
        addTeardownBlock { @MainActor in column.pty?.hangUp() }
        return column
    }

    /// A shell slower to start than the launch's patience: the line waits for
    /// its prompt, then goes in whole, and nothing restarts the shell.
    func testALongLaunchWaitsForTheShellsPrompt() throws {
        let column = try column(zsh: "sleep 1.5", bash: "sleep 1.5")
        column.launchInShell(launch, patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0, "typed into its first shell")
    }

    /// A long line waits past its patience while the shell's startup waits on
    /// a line-mode question, then goes in at the prompt that follows the answer.
    func testALongLaunchWaitsOutAQuestionOfTheStartup() throws {
        let column = try column(zsh: "read -r answer", bash: "read -r answer")
        column.launchInShell(launch, patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch waiting past its patience") { column.shellLaunch?.toldLate == true }
        XCTAssertNil(column.shellLaunch?.typed)
        column.pty?.sendRaw("yes\n")
        waitUntil("the launch ran") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A line the shell ran and was done with between two looks counts as run: it never runs again.
    func testAQuickLaunchRunsOnce() throws {
        let column = try column()
        column.launchInShell(longLine(then: "/bin/echo x >> '\(home.path)/count'"), patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("count") == "x\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
        XCTAssertEqual(file("count"), "x\n")
    }

    /// A multiplexer the shell's startup became (`exec tmux`), reading keys
    /// as typed, gets the line once the patience is out.
    func testAMultiplexerTheStartupLeftInFrontGetsTheLine() throws {
        let program = "cp /bin/cat \"$HOME/tmux\"; codesign -s - -f \"$HOME/tmux\" 2> /dev/null; stty -icanon min 1 time 0; exec \"$HOME/tmux\" > \"$HOME/received\""
        let column = try column(zsh: program, bash: program)
        column.launchInShell(launch, patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the program got the line") { self.file("received") == self.launch + "\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A program the startup left reading lines never gets even a short line.
    func testAShortLineNeverGoesToAProgramReadingLines() throws {
        let program = "/bin/cat > \"$HOME/received\""
        let column = try column(zsh: program, bash: "set -m; " + program, firstOnly: true)
        column.launchInShell("/bin/echo ran > '\(home.path)/ran'", patience: 0.25, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 1)
        XCTAssertEqual(file("received"), "")
    }

    /// A short line a question of the startup takes as its answer runs in a new shell.
    func testAShortLineAQuestionTakesRunsInANewShell() throws {
        let column = try column(zsh: "read -r answer", bash: "read -r answer", firstOnly: true)
        column.launchInShell("/bin/echo ran > '\(home.path)/ran'", patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// Keys the user types with no prompt in sight leave the launch to them:
    /// nothing hangs up what they type into.
    func testKeysTypedBeforeAnyPromptLeaveItToTheUser() throws {
        let column = try column(zsh: "read -r answer", bash: "read -r answer")
        column.launchInShell(launch, patience: 0.25, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the shell started") { column.pty?.shellPID != nil }
        column.pty?.sendRaw("y")
        waitUntil("the launch let go") { column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A shell reading its prompt in line mode gets a line short enough for it.
    func testAShellWithoutLineEditorGetsAShortLine() throws {
        let column = try column(zsh: "unsetopt zle", bash: "set +o emacs +o vi")
        column.launchInShell("/bin/echo ran > '\(home.path)/ran'", patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A line typed at the prompt that the shell doesn't run (Return does
    /// nothing in it) is run as the command of a new shell.
    func testALaunchTheShellDoesNotRunBecomesItsCommand() throws {
        let column = try column(zsh: "bindkey -r '^M'; bindkey -r '^J'", bash: "bind -r '\\C-m'; bind -r '\\C-j'", firstOnly: true)
        column.launchInShell(launch, patience: 1, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// A line editor still working on the line past the patience (slow
    /// highlighting on each key) runs it in its first shell.
    func testALineEditorStillAtWorkIsNotRestarted() throws {
        let busy = "end=$((SECONDS + 2)); while (( SECONDS < end )); do :; done"
        let column = try column(
            zsh: "busy() { \(busy); zle accept-line }; zle -N busy; bindkey '^J' busy",
            bash: "bind -x '\"\\C-xb\": \(busy)'; bind '\"\\C-xa\": accept-line'; bind '\"\\C-j\": \"\\C-xb\\C-xa\"'",
            firstOnly: true
        )
        column.launchInShell(launch, patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A program in front that isn't a multiplexer (a picker, a pager) never
    /// gets the line: past the last chance, it runs in a new shell.
    func testAProgramInFrontOtherThanAMultiplexerDoesNotGetTheLine() throws {
        let program = "stty -icanon min 1 time 0; /bin/cat > \"$HOME/received\""
        let column = try column(zsh: program, bash: "set -m; " + program, firstOnly: true)
        column.launchInShell(launch, patience: 0.25, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 1)
        XCTAssertEqual(file("received"), "")
    }

    /// A line editor at work on the line forever still has a last chance: then the line runs in a new shell.
    func testALineEditorForeverAtWorkHasALastChance() throws {
        let column = try column(
            zsh: "busy() { while :; do :; done }; zle -N busy; bindkey '^J' busy",
            bash: "bind -x '\"\\C-j\": while :; do :; done'",
            firstOnly: true
        )
        column.launchInShell(launch, patience: 0.25, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// With job control off, the program the line starts stays in the shell's
    /// group: running past the patience, it is never hung up.
    func testAProgramTheLineStartsWithoutJobControlKeepsRunning() throws {
        let column = try column(zsh: "unsetopt monitor", bash: "set +m")
        column.launchInShell(longLine(then: "echo ran > '\(home.path)/ran'; /bin/cat > /dev/null"), patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// Keys typed before the prompt, the line typed after them, leave it to the user too.
    func testKeysTypedBeforeThePromptLeaveItToTheUser() throws {
        let column = try column(zsh: "sleep 1; bindkey -r '^M'; bindkey -r '^J'", bash: "sleep 1; bind -r '\\C-m'; bind -r '\\C-j'", firstOnly: true)
        column.launchInShell(launch, patience: 2, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the shell started") { column.pty?.shellPID != nil }
        column.pty?.sendRaw("y")
        waitUntil("the line typed") { column.shellLaunch?.typed != nil }
        waitUntil("the launch let go") { column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// A job of the startup in a group of its own (a prompt's helper) doesn't
    /// count as the line running: the unrun line still runs in a new shell.
    func testALaunchNotRunBesideABackgroundJobStillRuns() throws {
        let column = try column(
            zsh: "sleep 60 & bindkey -r '^M'; bindkey -r '^J'", bash: "set -m; sleep 60 & bind -r '\\C-m'; bind -r '\\C-j'", firstOnly: true
        )
        column.launchInShell(launch, patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// A shell the startup opens without `exec` gets the line at its prompt.
    func testAShellTheStartupOpensGetsTheLine() throws {
        let column = try column(
            zsh: "[ -z \"$INNER\" ] && INNER=1 /bin/zsh -i", bash: "INNER=1 /bin/bash -i"
        )
        column.launchInShell(launch, patience: 0.5, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the launch ran") { self.file("ran") == "ran\n" && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
    }

    /// Keys typed after the line leave it to the user: nothing restarts their shell.
    func testKeysTypedAfterTheLaunchLeaveItToTheUser() throws {
        let column = try column(zsh: "bindkey -r '^M'; bindkey -r '^J'", bash: "bind -r '\\C-m'; bind -r '\\C-j'", firstOnly: true)
        column.launchInShell(launch, patience: 1, now: ProcessInfo.processInfo.systemUptime)
        waitUntil("the line typed") { column.shellLaunch?.typed != nil }
        column.pty?.sendRaw("y")
        waitUntil("the launch let go") { column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
        XCTAssertEqual(file("ran"), "")
    }
}
