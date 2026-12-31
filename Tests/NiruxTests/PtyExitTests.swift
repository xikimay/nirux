import Darwin
import XCTest
@testable import Nirux

@MainActor
final class PtyExitTests: XCTestCase {
    private func openDescriptors() -> Set<Int32> {
        Set((0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 })
    }

    /// A program can close its terminal and go on. The descriptor's number
    /// then goes to the next file Nirux opens: no key may reach that one.
    func testKeysNeverReachTheFileThatTookAClosedTerminalsNumber() throws {
        let folder = try temporaryFolder("nirux-exit")
        useStateFolder(folder.path)
        let shell = PtySession()
        let before = openDescriptors()
        shell.start(shell: "/usr/bin/perl", args: ["-e", "sleep 1 until -e 'close'; close STDIN; close STDOUT; close STDERR; sleep 60"], cwd: folder.path)
        let terminal = try XCTUnwrap(openDescriptors().subtracting(before).first { isatty($0) == 1 })
        FileManager.default.createFile(atPath: folder.appendingPathComponent("close").path, contents: nil)
        waitUntil("the terminal to close") { fcntl(terminal, F_GETFD) == -1 }
        XCTAssertFalse(shell.hasExited)

        let file = open(folder.appendingPathComponent("file").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertEqual(dup2(file, terminal), terminal)
        defer { [file, terminal].forEach { close($0) } }
        shell.sendRaw("typed")
        XCTAssertEqual(lseek(file, 0, SEEK_END), 0)
    }
}
