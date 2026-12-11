import AppKit
import GhosttyTerminal
import XCTest
@testable import Nirux

/// A closed workspace's terminal goes, and Ghostty's controller and surface
/// with it (the surface is the terminal's own): a closure, observer or list
/// that kept one would keep a renderer, its GPU memory and its threads for
/// as long as Nirux runs.
@MainActor
final class WorkspaceCloseReleaseTests: XCTestCase {
    func testClosingAWorkspaceFreesItsTerminalControllerAndSurface() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            weak var column: ColumnState?
            weak var terminal: TerminalView?
            weak var controller: TerminalController?
            // Out of the test's own autorelease pool, which drains only once
            // the test ends.
            try autoreleasepool {
                shell.addWorkspace(title: "closing", cwd: harness.repo, activate: false)
                let first = try XCTUnwrap(shell.workspaces.first { $0.title == "closing" }?.columns.first)
                column = first
                terminal = first.terminalView
                controller = first.terminalView?.controller
            }
            harness.waitUntil("the terminal's surface") { column?.hasSurface == true }

            // From the run loop, as a click closes it: its pool drains there.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let index = shell.workspaces.firstIndex(where: { $0.title == "closing" }) else { return }
                    shell.closeWorkspace(at: index)
                }
            }
            harness.waitUntil("the closed workspace's terminal and controller freed") {
                column == nil && terminal == nil && controller == nil
            }
        }
    }

    /// A terminal still held when its workspace or column closes before its
    /// shell starts never starts one: no hang-up would end it.
    func testAClosedTerminalStartsNoShell() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "closing", cwd: harness.repo, activate: false)
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "closing" })
            let workspace = shell.workspaces[index]
            workspace.addColumn(cwd: harness.repo)
            let ptys = try workspace.columns.map { try XCTUnwrap($0.pty) }
            XCTAssertEqual(ptys.count, 2)
            XCTAssertTrue(ptys.allSatisfy { $0.shellPID == nil }, "their starts are still scheduled")
            workspace.closeColumn(at: 1)
            shell.closeWorkspace(at: index)
            ptys.forEach { $0.start(cwd: harness.repo) }
            defer { ptys.compactMap(\.shellPID).forEach { kill($0, SIGKILL) } }
            XCTAssertEqual(ptys.map(\.shellPID), [nil, nil])
        }
    }
}
