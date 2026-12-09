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

    private var ran: URL { home.appendingPathComponent("ran") }

    /// Longer than the terminal's line mode keeps of a line: only its start
    /// would arrive, without its Return. It stays in front until the shell hangs up.
    private var launch: String {
        ": \(String(repeating: "x", count: PtySession.inputQueueBytes + 200)); printf ran > '\(ran.path)'; /bin/cat > /dev/null"
    }

    /// A terminal whose shells run `zsh` (or `bash`) at their start; `firstOnly`: its first shell only.
    private func column(zsh: String, bash: String, firstOnly: Bool = false) throws -> ColumnState {
        for (file, code) in [(".zshrc", zsh), (".bash_profile", bash)] {
            let startup = firstOnly ? "if [ ! -e \"$HOME/first\" ]; then : > \"$HOME/first\"; \(code); fi\n" : code + "\n"
            try startup.write(to: home.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let column = ColumnState(cwd: home.path, environment: ["HOME": home.path])
        addTeardownBlock { @MainActor in column.pty?.hangUp() }
        return column
    }

    private func launch(in column: ColumnState, patience: TimeInterval = ColumnState.shellLaunchPatience) {
        column.launchInShell(launch, patience: patience, now: Date().timeIntervalSince1970)
    }

    /// The shell's startup takes longer than the launch takes to come: the
    /// line waits for its prompt, then goes in whole.
    func testALongLaunchWaitsForTheShellsPrompt() throws {
        let column = try column(zsh: "sleep 1", bash: "sleep 1")
        launch(in: column)
        waitUntil("the launch ran") { FileManager.default.fileExists(atPath: self.ran.path) && column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0, "typed into its first shell")
    }

    /// A shell that never shows its prompt is started again, running the launch itself.
    func testAShellWithNoPromptRunsTheLaunchAsItsCommand() throws {
        let column = try column(zsh: "sleep 60", bash: "sleep 60", firstOnly: true)
        launch(in: column, patience: 1)
        waitUntil("the launch ran") { FileManager.default.fileExists(atPath: self.ran.path) }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// A line typed that the shell doesn't run (Return does nothing in it) is
    /// run as the command of a new shell.
    func testALaunchTheShellDoesNotRunBecomesItsCommand() throws {
        let column = try column(zsh: "bindkey -r '^M'; bindkey -r '^J'", bash: "bind -r '\\C-m'; bind -r '\\C-j'", firstOnly: true)
        launch(in: column, patience: 1)
        waitUntil("the launch ran") { FileManager.default.fileExists(atPath: self.ran.path) }
        XCTAssertEqual(column.shellGeneration, 1)
    }

    /// Keys typed after the line leave it to the user: nothing restarts their shell.
    func testKeysTypedAfterTheLaunchLeaveItToTheUser() throws {
        let column = try column(zsh: "bindkey -r '^M'; bindkey -r '^J'", bash: "bind -r '\\C-m'; bind -r '\\C-j'", firstOnly: true)
        launch(in: column, patience: 1)
        waitUntil("the line typed") { column.shellLaunch?.isTyped == true }
        column.pty?.sendRaw("y")
        waitUntil("the launch let go") { column.shellLaunch == nil }
        XCTAssertEqual(column.shellGeneration, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))
    }
}
