import XCTest
import os
@testable import Nirux

private struct Left<Inner> {}
private struct Right<Inner> {}

@MainActor
final class ForkedProgramTests: XCTestCase {
    /// The Swift runtime makes each array type the first time it is used, under a lock.
    private nonisolated static func makeArrayTypes<Inner>(of _: Inner.Type, depth: Int, while isWanted: () -> Bool) {
        guard depth > 0, isWanted() else { return }
        _ = [UnsafeMutablePointer<Inner>?](repeating: nil, count: 1)
        makeArrayTypes(of: Left<Inner>.self, depth: depth - 1, while: isWanted)
        makeArrayTypes(of: Right<Inner>.self, depth: depth - 1, while: isWanted)
    }

    /// In the forked child, a lock another thread held at the fork is never
    /// released: a shell whose start took it trapped, 10 of 300 here.
    func testEveryShellStartsWhateverLocksTheOtherThreadsHold() throws {
        let folder = try temporaryFolder("nirux-fork")
        useStateFolder(folder.path)
        let started = folder.appendingPathComponent("started")
        let isWanted = OSAllocatedUnfairLock(initialState: true)
        defer { isWanted.withLock { $0 = false } }
        func keepMakingTypes<Root>(from _: Root.Type) {
            let body: @Sendable () -> Void = { Self.makeArrayTypes(of: Root.self, depth: 18) { isWanted.withLock { $0 } } }
            Thread(block: body).start()
        }
        keepMakingTypes(from: Int16.self)
        keepMakingTypes(from: Int32.self)
        keepMakingTypes(from: Int64.self)
        let (batches, batch) = (5, 60)
        for _ in 0..<batches {
            let shells = (0..<batch).map { _ in
                let shell = PtySession()
                shell.start(shell: "/bin/sh", args: ["-c", "printf x >> '\(started.path)'"], cwd: folder.path)
                return shell
            }
            waitUntil("every shell to end") { shells.allSatisfy(\.hasExited) }
        }
        XCTAssertEqual(try String(contentsOf: started, encoding: .utf8).count, batches * batch)
    }

    /// Its folder, its arguments and its environment: Nirux's, byte for byte, with the terminal's own.
    func testAShellGetsWhatItsTerminalGaveIt() throws {
        let folder = try temporaryFolder("nirux-fork")
        useStateFolder(folder.path)
        let notUTF8: [CChar] = [0x61, -1, 0x62]
        setenv("NIRUX_TESTS_NOT_UTF8", notUTF8 + [0], 1)
        addTeardownBlock { unsetenv("NIRUX_TESTS_NOT_UTF8") }
        let shell = PtySession()
        shell.start(
            shell: "/bin/sh",
            args: ["-c", #"printf '%s\n' "$(pwd -P)" "$1" "$TERM" "$LANG" "$GIVEN" "$NIRUX_TESTS_NOT_UTF8" > out"#, "sh", "an argument"],
            cwd: folder.path, environment: ["GIVEN": "a=b c", "LANG": "fr_FR.UTF-8"]
        )
        waitUntil("the shell to end") { shell.hasExited }
        let expected = [try XCTUnwrap(folder.path.realPath), "an argument", "xterm-256color", "fr_FR.UTF-8", "a=b c", ""].joined(separator: "\n")
        XCTAssertEqual(
            try Data(contentsOf: folder.appendingPathComponent("out")),
            Data(expected.utf8) + notUTF8.map { UInt8(bitPattern: $0) } + Data("\n".utf8)
        )
    }
}
