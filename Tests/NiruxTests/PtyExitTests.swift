import XCTest
@testable import Nirux

@MainActor
final class PtyExitTests: XCTestCase {
    /// Throwaway: many shells ending one after another while main is free.
    func testManyShellsEnd() throws {
        let folder = try temporaryFolder("nirux-exit")
        useStateFolder(folder.path)
        for _ in 0..<(Int(ProcessInfo.processInfo.environment["ZZ_BATCHES"] ?? "") ?? 100) {
            let shells = (0..<60).map { _ in
                let shell = PtySession()
                shell.start(shell: "/bin/cat", args: [], cwd: folder.path)
                return shell
            }
            waitUntil("every shell to run") { shells.allSatisfy { $0.childCwd != nil } }
            for shell in shells {
                shell.hangUp()
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            }
            waitUntil("every shell to end") { shells.allSatisfy(\.hasExited) }
        }
    }
}
