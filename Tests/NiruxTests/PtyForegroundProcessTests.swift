import XCTest
@testable import Nirux

final class PtyForegroundProcessTests: XCTestCase {
    /// A Codex holds its thread's rollout open as long as it runs, which the
    /// import list reads (a copy of `sleep` named codex stands in).
    func testFilesCodexHoldsNamesTheRolloutItHasOpen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-holds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let codex = folder.appendingPathComponent("codex"), rollout = folder.appendingPathComponent("rollout.jsonl")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: codex.path)
        try Data("{}\n".utf8).write(to: rollout)
        let process = Process()
        process.executableURL = codex
        process.arguments = ["30"]
        process.standardInput = try FileHandle(forReadingFrom: rollout)
        try process.run()
        defer { process.terminate() }

        let path = try XCTUnwrap(rollout.path.realPath)
        XCTAssertEqual(NiruxShellView.filesCodexHolds()?.contains(path), true)
        process.terminate()
        process.waitUntilExit()
        XCTAssertEqual(NiruxShellView.filesCodexHolds()?.contains(path), false)
        // Unreadable both: another account's process holds none of this
        // account's files (mDNSResponder runs as _mdnsresponder), root's may.
        XCTAssertEqual(NiruxShellView.filesHeld(byProcessesNamed: { $0 == "mDNSResponder" }), [])
        XCTAssertNil(NiruxShellView.filesHeld(byProcessesNamed: { $0 == "launchd" }))
    }

    /// The rollouts Nirux Cloud may read a Codex's steps from: its own, or
    /// under an npm install its native `codex`'s, never one a command of
    /// it opened (`sleep`s holding them stand in, named by the snapshot).
    func testRolloutsHeldByACodexAreItsOwnAndItsNativeCodexsOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-rollouts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["node", "codex", "zsh"]
        let rollouts = names.map { folder.appendingPathComponent("rollout-2026-12-11T09-30-00-\($0).jsonl") }
        let holders = try rollouts.map { rollout in
            try Data("{}\n".utf8).write(to: rollout)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            process.standardInput = try FileHandle(forReadingFrom: rollout)
            try process.run()
            return process
        }
        defer { holders.forEach { $0.terminate() } }
        let pids = holders.map(\.processIdentifier)
        let snapshot = ProcessSnapshot(entries: names.indices.map { index in
            .init(
                pid: pids[index], parentPID: index == 0 ? 1 : pids[index - 1], processGroupID: pids[0],
                terminalForegroundProcessGroupID: pids[0], name: names[index], startedAt: TimeInterval(index), arguments: [names[index]]
            )
        })

        let held = NiruxShellView.rollouts(heldBy: ProcessInstance(pid: pids[0], startedAt: 0), in: snapshot)
        XCTAssertEqual(Set(held), Set(try rollouts.prefix(2).map { try XCTUnwrap($0.path.realPath) }))
    }

    func testForegroundGroupSelectsCodexAfterBackgroundSibling() {
        let snapshot = ProcessSnapshot(entries: [
            .init(
                pid: 10, parentPID: 1, processGroupID: 10,
                terminalForegroundProcessGroupID: 30,
                name: "zsh", startedAt: 10, arguments: ["zsh"]
            ),
            .init(
                pid: 20, parentPID: 10, processGroupID: 20,
                terminalForegroundProcessGroupID: 30,
                name: "sleep", startedAt: 20, arguments: ["sleep", "600"]
            ),
            .init(
                pid: 30, parentPID: 10, processGroupID: 30,
                terminalForegroundProcessGroupID: 30,
                name: "codex", startedAt: 30,
                arguments: ["codex", "resume", "thread-a", "--sandbox", "read-only"]
            )
        ])

        let process = snapshot.foregroundProcess(shellPID: 10)

        XCTAssertEqual(process?.instance.pid, 30)
        XCTAssertEqual(process?.name, "codex")
    }

    func testForegroundInstanceMatchesTheForegroundProcessWithoutItsArguments() {
        let snapshot = ProcessSnapshot(entries: [
            .init(pid: 10, parentPID: 1, processGroupID: 10, terminalForegroundProcessGroupID: 30,
                  name: "zsh", startedAt: 10, arguments: ["zsh"]),
            .init(pid: 30, parentPID: 10, processGroupID: 30, terminalForegroundProcessGroupID: 30,
                  name: "claude", startedAt: 30, arguments: ["claude"])
        ])
        XCTAssertEqual(snapshot.foregroundInstance(shellPID: 10), snapshot.foregroundProcess(shellPID: 10)?.instance)
        XCTAssertEqual(snapshot.foregroundInstance(shellPID: 10), ProcessInstance(pid: 30, startedAt: 30))
        XCTAssertNil(snapshot.foregroundInstance(shellPID: 99))

        XCTAssertTrue(snapshot.contains(ProcessInstance(pid: 30, startedAt: 30)))
        XCTAssertFalse(snapshot.contains(ProcessInstance(pid: 30, startedAt: 31)), "a reused pid is another process")
        XCTAssertFalse(snapshot.contains(ProcessInstance(pid: 31, startedAt: 30)))
    }

    func testForegroundProcessFallsBackWhenGroupIsUnavailable() {
        let snapshot = ProcessSnapshot(entries: [
            .init(
                pid: 10, parentPID: 1, processGroupID: 10,
                terminalForegroundProcessGroupID: -1,
                name: "zsh", startedAt: 10, arguments: ["zsh"]
            ),
            .init(
                pid: 20, parentPID: 10, processGroupID: 20,
                terminalForegroundProcessGroupID: -1,
                name: "sleep", startedAt: 20, arguments: ["sleep", "600"]
            )
        ])

        let process = snapshot.foregroundProcess(shellPID: 10)

        XCTAssertEqual(process?.instance.pid, 20)
        XCTAssertEqual(process?.name, "sleep")
    }

    func testNativeCodexEmitterBelongsToNodeWrapperForegroundJob() throws {
        let native = ProcessInstance(pid: 31, startedAt: 31)
        let snapshot = ProcessSnapshot(entries: [
            .init(
                pid: 10, parentPID: 1, processGroupID: 10,
                terminalForegroundProcessGroupID: 30,
                name: "zsh", startedAt: 10, arguments: ["zsh"]
            ),
            .init(
                pid: 20, parentPID: 10, processGroupID: 20,
                terminalForegroundProcessGroupID: 30,
                name: "sleep", startedAt: 20, arguments: ["sleep", "600"]
            ),
            .init(
                pid: 30, parentPID: 10, processGroupID: 30,
                terminalForegroundProcessGroupID: 30,
                name: "node", startedAt: 30,
                arguments: ["node", "/usr/local/lib/node_modules/@openai/codex/bin/codex.js"]
            ),
            .init(
                pid: native.pid, parentPID: 30, processGroupID: 30,
                terminalForegroundProcessGroupID: 30,
                name: "codex", startedAt: native.startedAt,
                arguments: ["/usr/local/lib/node_modules/@openai/codex/vendor/codex"]
            )
        ])
        let foreground = try XCTUnwrap(snapshot.foregroundProcess(shellPID: 10))
        var tracker = ForegroundSessionTracker.codex

        XCTAssertEqual(foreground.instance.pid, 30)
        XCTAssertEqual(foreground.name, "codex")
        XCTAssertTrue(snapshot.isProcess(native, inForegroundProcessGroupOf: 10))
        XCTAssertFalse(snapshot.isProcess(
            ProcessInstance(pid: 20, startedAt: 20),
            inForegroundProcessGroupOf: 10
        ))
        XCTAssertFalse(snapshot.isProcess(
            ProcessInstance(pid: native.pid, startedAt: 32),
            inForegroundProcessGroupOf: 10
        ))
        XCTAssertTrue(tracker.capture(
            sessionID: "thread-a",
            emitterBelongsToForegroundJob: snapshot.isProcess(
                native,
                inForegroundProcessGroupOf: 10
            ),
            foregroundProcess: foreground
        ))
        XCTAssertEqual(tracker.sessionID(for: foreground), "thread-a")
    }

    func testForegroundProcessIsNilForExitedShell() {
        let snapshot = ProcessSnapshot(entries: [])

        XCTAssertNil(snapshot.foregroundProcess(shellPID: 10))
    }

    func testChildOfMatchesOnlyALiveDirectChild() {
        let snapshot = ProcessSnapshot(entries: [
            .init(pid: 20, parentPID: 10, processGroupID: 20, terminalForegroundProcessGroupID: 20,
                  name: "claude", startedAt: 20, arguments: ["claude"]),
            .init(pid: 21, parentPID: 20, processGroupID: 20, terminalForegroundProcessGroupID: 20,
                  name: "claude", startedAt: 21, arguments: ["claude"]),
            .init(pid: 22, parentPID: 21, processGroupID: 20, terminalForegroundProcessGroupID: 20,
                  name: "node", startedAt: 22, arguments: ["node", "server.js"])
        ])

        XCTAssertTrue(snapshot.isProcess(ProcessInstance(pid: 21, startedAt: 21), childOf: 20))
        XCTAssertFalse(snapshot.isProcess(ProcessInstance(pid: 22, startedAt: 22), childOf: 20), "grandchild")
        XCTAssertFalse(snapshot.isProcess(ProcessInstance(pid: 21, startedAt: 5), childOf: 20), "reused pid")
    }

    /// Processes started between the size query and the read fail it
    /// (ENOMEM): an empty table would show every column without its agent.
    func testProcessTableReadAgainWhenProcessesStartMidRead() {
        let stride = MemoryLayout<kinfo_proc>.stride
        var capacities: [Int] = []
        let table = ProcessSnapshot.readProcessTable { buffer, size in
            guard let buffer else {
                size = 2 * stride
                return 0
            }
            capacities.append(size / stride)
            guard capacities.count > 1 else { return ENOMEM }
            let procs = buffer.bindMemory(to: kinfo_proc.self, capacity: size / stride)
            for index in 0..<3 {
                procs[index] = kinfo_proc()
                procs[index].kp_proc.p_pid = pid_t(100 + index)
            }
            size = 3 * stride
            return 0
        }
        XCTAssertEqual(table.map(\.kp_proc.p_pid), [100, 101, 102])
        // More room than the kernel's estimate, and more on each try.
        guard capacities.count == 2 else { return XCTFail("read \(capacities.count) times") }
        XCTAssertGreaterThan(capacities[0], 2)
        XCTAssertGreaterThan(capacities[1], capacities[0])
    }

    /// A live snapshot reads a process's arguments once: a later ask for
    /// more reads them again, one for fewer gets the first ones, and a read
    /// that gave none (it failed) is read again.
    func testALiveSnapshotRemembersEachProcesssArguments() {
        let snapshot = ProcessSnapshot()
        let arguments = ["/bin/sh"] + (1...40).map { "a\($0)" }
        var reads: [Int] = []
        var fails = true
        let read = { (_: pid_t, maxArgs: Int) -> [String] in
            reads.append(maxArgs)
            return fails ? [] : Array(arguments.prefix(maxArgs))
        }
        XCTAssertEqual(snapshot.resolvedArguments(of: 1, maxArgs: 8, read: read), [])
        fails = false
        XCTAssertEqual(snapshot.resolvedArguments(of: 1, maxArgs: 8, read: read), Array(arguments.prefix(8)))
        XCTAssertEqual(snapshot.resolvedArguments(of: 1, maxArgs: 8, read: read), Array(arguments.prefix(8)))
        XCTAssertEqual(snapshot.resolvedArguments(of: 1, maxArgs: 32, read: read), Array(arguments.prefix(32)))
        XCTAssertEqual(snapshot.resolvedArguments(of: 1, maxArgs: 8, read: read), Array(arguments.prefix(8)))
        XCTAssertEqual(reads, [8, 8, 32])
    }

    /// The kernel's arguments of a live process, remembered once read.
    @MainActor
    func testALiveSnapshotReadsAProcesssArguments() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line; true", "sh"] + (1...40).map { "a\($0)" }
        process.standardInput = Pipe()
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        let pid = process.processIdentifier
        waitUntil("its arguments", timeout: 5) { ProcessSnapshot.arguments(of: pid, maxArgs: 64).count == 44 }

        let snapshot = ProcessSnapshot()
        // A read can fail for a moment; one that did isn't remembered.
        waitUntil("its first 32 arguments", timeout: 5) { snapshot.resolvedArguments(of: pid, maxArgs: 32).count == 32 }
        let all = snapshot.resolvedArguments(of: pid, maxArgs: 32)
        XCTAssertEqual(all.suffix(2), ["a27", "a28"])
        XCTAssertEqual(snapshot.resolvedArguments(of: pid, maxArgs: 8), Array(all.prefix(8)))
    }
}
