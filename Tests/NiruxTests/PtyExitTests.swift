import Darwin
import XCTest
@testable import Nirux

@MainActor
final class PtyExitTests: XCTestCase {
    private func openTerminals() -> Set<Int32> {
        Set((0..<getdtablesize()).filter { isatty($0) == 1 })
    }

    /// With another terminal's descriptor, a shell could read it and type into
    /// it, and closing that terminal would not hang its programs up.
    func testAShellHoldsNoOtherTerminal() throws {
        let folder = try temporaryFolder("nirux-exit")
        useStateFolder(folder.path)
        let (first, second) = (PtySession(), PtySession())
        let before = openTerminals()
        first.start(shell: "/bin/cat", args: [], cwd: folder.path)
        let terminal = try XCTUnwrap(openTerminals().subtracting(before).first)
        second.start(shell: "/usr/bin/perl", args: ["-MPOSIX=isatty", "-e", "open OUT, '>held'; print OUT join ' ', grep { isatty($_) } 0..255"], cwd: folder.path)
        waitUntil("the second shell to end") { second.hasExited }
        let held = try String(contentsOf: folder.appendingPathComponent("held"), encoding: .utf8).split(separator: " ").compactMap { Int32($0) }
        XCTAssertEqual(held.filter { [0, terminal].contains($0) }, [0])
    }

    /// A program can close its terminal and go on. The descriptor's number
    /// then goes to the next file Nirux opens: no key may reach that one.
    func testKeysNeverReachTheFileThatTookAClosedTerminalsNumber() throws {
        let folder = try temporaryFolder("nirux-exit")
        useStateFolder(folder.path)
        let shell = PtySession()
        let before = openTerminals()
        shell.start(shell: "/usr/bin/perl", args: ["-e", "sleep 1 until -e 'close'; close STDIN; close STDOUT; close STDERR; sleep 60"], cwd: folder.path)
        let terminal = try XCTUnwrap(openTerminals().subtracting(before).first)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("close").path, contents: nil)
        waitUntil("the terminal to close") { isatty(terminal) != 1 }
        XCTAssertFalse(shell.hasExited)

        let file = open(folder.appendingPathComponent("file").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertEqual(dup2(file, terminal), terminal)
        defer { [file, terminal].forEach { close($0) } }
        shell.sendRaw("typed")
        XCTAssertEqual(lseek(file, 0, SEEK_END), 0)
    }
}
