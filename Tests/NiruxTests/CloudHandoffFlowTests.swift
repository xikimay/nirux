import XCTest
@testable import Nirux

/// Send Online and Resume Here move a Claude task to Nirux Cloud and back,
/// one copy running at a time: its Claude stops here before the server owns
/// it and starts here again with the conversation the server hands back. A
/// move refused or failed half-way leaves the task running here, its files
/// and conversation as they were.
@MainActor
final class CloudHandoffFlowTests: XCTestCase {
    nonisolated private static let server = URL(string: "https://nirux.example.com")!

    func testATaskGoesOnlineAndComesBack() throws {
        try withClaudeTask { harness, task, cloud, transcript, worker in
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(harness.alerts.last, "Send “\(task.title)” online?")
            let details = try XCTUnwrap(harness.alertDetails.last)
            let folder = task.cwd.tildePath(home: harness.shell.sideEffects.homeDirectory())
            XCTAssertTrue(details.contains("Its folder, \(folder): every file but those a .gitignore leaves out, as an archive ("), details)
            XCTAssertTrue(details.contains("), to nirux.example.com."), details)
            XCTAssertTrue(details.contains("Its Claude conversation ("), details)
            XCTAssertEqual(harness.terminalRestarts.first, NiruxShellView.onlineNotice(Self.server))
            harness.waitUntil("Claude stopped here") { pty.foregroundProcess(snapshot: harness.shownReading())?.name != "claude" }
            let sent = try XCTUnwrap(cloud.imports.first)
            XCTAssertEqual(sent["title"] as? String, task.title)
            XCTAssertEqual(sent["workspace"] as? [String: String], ["kind": "folder"])
            let session = try XCTUnwrap(sent["session"] as? [String: Any])
            XCTAssertEqual(session["id"] as? String, task.cloudTask?.sessionID)
            XCTAssertEqual(session["transcript"] as? String, "{\"turn\":1}\n")
            XCTAssertNotNil((session["archive"] as? String).flatMap { Data(base64Encoded: $0) })
            XCTAssertEqual(harness.shell.cloudLine(task)?.text, "On Nirux Cloud")
            XCTAssertEqual(harness.shell.cloudLine(task)?.action, "Resume Here")
            XCTAssertEqual(task.columns.first?.cloudOverlay?.actionButton.title, "Resume Here", "the terminal says it too")
            let lead = try XCTUnwrap(harness.shell.workspaces.first { $0.isLead })
            let closed = try harness.callLeadTool(
                LeadTools.closeTask, ["task": task.title], from: lead, agentUUID: try XCTUnwrap(lead.leadAgentUUID)
            )
            XCTAssertTrue(closed.isError && closed.text.contains("runs on Nirux Cloud"), closed.text)
            XCTAssertTrue(FileManager.default.fileExists(atPath: task.cwd + "/notes.md"), "its folder stays")
            // The user's close says why, and how to get it back.
            harness.shell.requestCloseWorkspace(at: try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task }))
            XCTAssertFalse(task.isClosing)
            XCTAssertEqual(harness.shell.banner?.message, "Nirux Cloud holds “\(task.title)”. Close it once it is back here.")
            XCTAssertEqual(harness.shell.banner?.buttons.map(\.title), ["Resume Here"])
            XCTAssertTrue(menu(of: task, in: harness).contains("Resume Here"))

            // A relaunch keeps it online, its Claude stopped.
            harness.shell.saveState()
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id })
            XCTAssertEqual(saved.cloudTask, task.cloudTask)
            XCTAssertTrue(saved.columns.allSatisfy { $0.claudeSessionID == nil }, "no conversation to resume here")

            // Online, Claude added a turn and a file.
            cloud.handBack = { session in
                session["transcript"] = "{\"turn\":1}\n{\"turn\":2}\n"
                session["memory"] = ["MEMORY.md": "- learned online"]
                let online = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
                try? FileManager.default.copyItem(at: URL(fileURLWithPath: task.cwd), to: online)
                try? Data("done online\n".utf8).write(to: online.appendingPathComponent("result.md"))
                session["archive"] = (try? CloudSnapshot.archive(online))?.base64EncodedString()
            }
            let original = try XCTUnwrap(task.columns.first)
            task.addColumn(agentUUID: UUID().uuidString)
            let other = try XCTUnwrap(task.columns.last)
            task.columns.swapAt(0, task.columns.count - 1)
            let otherPTY = other.pty
            XCTAssertEqual(task.cloudTask?.workerID, original.agentUUID)
            harness.restartedAgent = worker.command(named: "claude")
            // Resume Here, a button on the task's row.
            harness.shell.isSidebarExpanded = true
            harness.shell.sidebar.isExpanded = true
            harness.shell.updateSidebar()
            let index = try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task })
            let resumeHere = SidebarHitRegion.offer(workspaceIndex: index, workspaceID: task.id, action: .cloud("Resume Here"))
            harness.waitUntil("Resume Here, armed, pressed") { harness.shell.sidebar.pressApprovalButton(resumeHere) }
            harness.waitUntil("the task back") { task.cloudTask == nil }
            XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "{\"turn\":1}\n{\"turn\":2}\n")
            XCTAssertEqual(try String(contentsOfFile: task.cwd + "/result.md", encoding: .utf8), "done online\n")
            XCTAssertEqual(try String(contentsOfFile: task.cwd + "/notes.md", encoding: .utf8), "draft\n")
            let memory = ProjectMemory.locate(folder: task.cwd, home: harness.shell.sideEffects.homeDirectory(), environment: [:]).directory
            XCTAssertEqual(try String(contentsOf: memory.appendingPathComponent("MEMORY.md"), encoding: .utf8), "- learned online")
            let resumed = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(resumed.contains("--resume") && resumed.contains(cloud.sessionIDs.first ?? "?"), resumed)
            harness.waitUntil("Claude resumed here") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            XCTAssertTrue(other.pty === otherPTY)
            XCTAssertNil(harness.shell.cloudLine(task))
            XCTAssertNil(original.cloudOverlay)
        }
    }

    /// The task goes on there, the row says the last reason, and asking again brings it back.
    func testATaskTheServerCantGiveBackSaysWhy() throws {
        try withClaudeTask { harness, task, cloud, _, worker in
            let shell = harness.shell
            shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && shell.cloudMoves[task.id] == nil }
            for reason in ["its files are over 24 MB packed.", "the server refused it."] {
                cloud.stays = reason
                shell.resumeHere(task)
                harness.waitUntil("the server's reason") { shell.cloudMoves[task.id] == nil }
                XCTAssertEqual(shell.cloudLine(task)?.text, "Couldn’t come back · " + reason)
                XCTAssertEqual(shell.cloudLine(task)?.action, "Retry")
                XCTAssertEqual(shell.toast?.message, "Couldn’t bring the task back: " + reason)
            }
            XCTAssertEqual(harness.terminalRestarts.count, 1, "Claude starts nowhere here")
            XCTAssertEqual(shell.cloudLine(task)?.mark, .error)
            cloud.status = "needs-you"
            shell.refreshCloudStatuses()
            harness.waitUntil("its question there") { shell.cloudLine(task)?.mark == .needsYou }
            XCTAssertEqual(shell.cloudLine(task)?.text, "Couldn’t come back · needs you · the server refused it.")
            cloud.status = nil
            cloud.losesJournal = true
            shell.resumeHere(task)
            harness.waitUntil("the refusal without its reason") { shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(shell.cloudLine(task)?.text, "Couldn’t come back · It stays on the server, and why couldn’t be read.")
            (cloud.stays, cloud.losesJournal) = (nil, false)
            harness.restartedAgent = worker.command(named: "claude")
            shell.resumeHere(task)
            harness.waitUntil("the task back") { task.cloudTask == nil }
            let gaps = AgreementLog.shared.lines.load(spaceID: task.profileID).filter { if case .gap = $0 { true } else { false } }
            XCTAssertEqual(gaps.count, 2, "sent, then back: the user's words between them went to the server")
        }
    }

    func testAMoveIsRefusedWhileClaudeWorksOrTheServerIsOut() throws {
        try withClaudeTask { harness, task, cloud, _, _ in
            let column = try XCTUnwrap(task.columns.first)
            let uuid = try XCTUnwrap(column.agentUUID)
            try XCTUnwrap(column.pty).applyAgentHook(
                AgentHookEvent(kind: .claude, name: .userPromptSubmit, agentUUID: uuid, finalMessage: nil, timestamp: Date().timeIntervalSince1970),
                isUserFocused: false
            )
            harness.shell.sendOnline(task)
            XCTAssertEqual(harness.shell.toast?.message, "Claude is busy. Send the task online once it waits at its prompt, with nothing typed.")
            try XCTUnwrap(column.pty).applyAgentHook(
                AgentHookEvent(kind: .claude, name: .stop, agentUUID: uuid, finalMessage: nil, timestamp: Date().timeIntervalSince1970),
                isUserFocused: false
            )

            cloud.reachable = false
            let toasts = harness.shell.toastGeneration
            harness.shell.sendOnline(task)
            XCTAssertEqual(harness.shell.cloudLine(task)?.text, "Not sent yet · checking the server")
            harness.shell.sendOnline(task)
            XCTAssertEqual(harness.shell.toast?.message, "Send Online is already under way for this task.", "a second Send Online")
            harness.waitUntil("the refusal") { harness.shell.toastGeneration > toasts + 1 }
            XCTAssertTrue(harness.shell.toast?.message.hasPrefix("Couldn’t send the task online:") == true)
            XCTAssertNil(task.cloudTask)
            XCTAssertEqual(harness.terminalRestarts, [], "Claude never stopped")
            XCTAssertEqual(harness.alerts, [], "nothing asked before the server answers")
            XCTAssertTrue(cloud.imports.isEmpty)
        }
    }

    func testARejectedImportResumesOnlyTheOriginalWorker() throws {
        try withClaudeTask { harness, task, cloud, transcript, worker in
            cloud.refuseImport = { [weak harness] in
                harness?.restartedAgent = worker.command(named: "claude")
            }
            harness.shell.sendOnline(task)
            harness.waitUntil("the server refusal") { harness.shell.toast?.message.contains("It runs here again") == true }
            XCTAssertNil(task.cloudTask)
            XCTAssertEqual(harness.terminalRestarts.count, 2)
            XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "{\"turn\":1}\n")
        }
    }

    func testDelayedImportRecoversFromSavedStateAndIgnoresAnotherTaskWithTheSameTitle() throws {
        try withClaudeTask { harness, task, cloud, _, worker in
            cloud.beforeImport = { [weak harness] in
                let shell = try XCTUnwrap(harness?.shell)
                XCTAssertEqual(task.cloudTask?.phase, .importing)
                shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }))
                XCTAssertFalse(task.isClosing)
                var refusal = false
                shell.resumeTask(task, with: TaskAgentChoice(agent: .codex, model: nil)) { _, failed in refusal = failed }
                XCTAssertTrue(refusal)
            }
            cloud.hideImport = true
            cloud.loseAnswers = true
            harness.shell.sendOnline(task)
            let lead = try XCTUnwrap(harness.shell.workspaces.first { $0.isLead })
            let closed = try harness.callLeadTool(LeadTools.closeTask, ["task": task.title], from: lead, agentUUID: try XCTUnwrap(lead.leadAgentUUID))
            XCTAssertTrue(closed.isError)
            harness.shell.closeWorkspace(at: try XCTUnwrap(harness.shell.workspaces.firstIndex(where: { $0 === task })))
            XCTAssertFalse(task.isClosing)
            XCTAssertTrue(harness.shell.worktreeCleanupCandidate(path: task.cwd).inUseProblems.contains { $0.contains(task.title) })
            harness.waitUntil("the undecided import") { task.cloudTask?.phase == .importing && harness.shell.cloudMoves[task.id] == nil }
            task.cloudTask = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudTask)
            XCTAssertNil(task.cloudTask?.id)
            XCTAssertEqual(harness.shell.cloudLine(task)?.headline, "Sent, unconfirmed")
            XCTAssertEqual(harness.shell.cloudLine(task)?.action, "Recheck")
            harness.shell.resumeHere(task)
            harness.waitUntil("still waiting for this import") { harness.shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(cloud.requests, 0)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
            cloud.hideImport = false
            cloud.duplicateSession = true
            harness.shell.resumeHere(task)
            harness.waitUntil("two matching imports") { harness.shell.cloudMoves[task.id] == nil }
            XCTAssertNil(task.cloudTask?.id)
            XCTAssertEqual(cloud.requests, 0)
            cloud.duplicateSession = false
            harness.shell.resumeHere(task)
            harness.waitUntil("the import confirmed") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(cloud.requests, 0, "Recheck leaves the task online")
            XCTAssertEqual(harness.shell.cloudLine(task)?.headline, "On Nirux Cloud")
            harness.restartedAgent = worker.command(named: "claude")
            harness.shell.resumeHere(task)
            harness.waitUntil("the original conversation returned") { task.cloudTask == nil }
            XCTAssertEqual(cloud.requestedIDs, ["task_0000000001"])
            XCTAssertEqual(cloud.imports.count, 1)
            XCTAssertEqual(harness.terminalRestarts.count, 2)
        }
    }

    func testResumeHereRefusesWhenOnlyAnotherWorkerRemains() throws {
        try withClaudeTask { harness, task, cloud, _, _ in
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
            let sending = try XCTUnwrap(task.columns.first)
            task.addColumn(agentUUID: UUID().uuidString)
            let other = try XCTUnwrap(task.columns.last)
            task.closeColumn(at: try XCTUnwrap(task.columns.firstIndex { $0 === sending }))
            harness.shell.resumeHere(task)
            XCTAssertTrue(harness.shell.toast?.message.contains("no longer available") == true)
            XCTAssertEqual(cloud.requests, 0)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
            XCTAssertTrue(task.columns.contains { $0 === other })
            XCTAssertNotNil(task.cloudTask)
        }
    }

    func testAnOfflineOriginDoesNotHoldTheWorkerAndCleanupRetriesWithItsLease() throws {
        try withClaudeTask(repo: "repo") { harness, task, _, _, worker in
            let shell = harness.shell
            let fs = FileManager.default
            let bare = URL(fileURLWithPath: harness.home + "/origin.git")
            let offline = bare.appendingPathExtension("offline")
            let git = { (args: [String]) in try BoardConfigSuggestionsTests.git(args, at: task.cwd) }
            _ = try git(["init", "--bare", bare.path])
            let origin = "https://example.invalid/team/project.git"
            _ = try git(["config", "remote.origin.url", origin])
            _ = try git(["config", "url.\(bare.path).insteadOf", origin])
            shell.sideEffects.cloudArchiveLimit = 100
            shell.sendOnline(task)
            harness.waitUntil("the repository online") { task.cloudTask?.id != nil && shell.cloudMoves[task.id] == nil }
            let branch = try XCTUnwrap(task.cloudTask?.branch)
            XCTAssertEqual(harness.alerts, ["Send “Review invoices” through origin?"], "too large for the server: asked apart")
            let details = try XCTUnwrap(harness.alertDetails.first)
            XCTAssertTrue(details.contains("Pushed to \(origin), as the hidden branch \(branch)"), details)
            let ref = "refs/heads/" + branch
            let restart = shell.sideEffects.restartTaskTerminal
            shell.sideEffects.restartTaskTerminal = { _, _, _, _ in }
            shell.resumeHere(task)
            harness.waitUntil("files restored, restart pending") { task.cloudTask?.phase == .local && shell.cloudMoves[task.id] == nil }
            let expected = try XCTUnwrap(task.cloudTask?.restoreTarget)
            try fs.moveItem(at: bare, to: offline)
            shell.sideEffects.restartTaskTerminal = restart
            harness.restartedAgent = worker.command(named: "claude")
            shell.resumeHere(task)
            harness.waitUntil("local Claude restarted offline") {
                task.cloudTask == nil && task.columns.first?.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == "claude"
            }
            harness.waitUntil("offline cleanup attempted") { !shell.cloudCleanupRunning }
            let saved = try XCTUnwrap(Persistence.load()?.pendingCloudCleanups)
            XCTAssertEqual(saved.map(\.tip), [expected])
            XCTAssertEqual(saved.map(\.branch), [branch])
            try fs.moveItem(at: offline, to: bare)
            let remote = { (args: [String]) in try BoardConfigSuggestionsTests.git(args, at: bare.path) }
            let moved = try remote(["rev-parse", expected + "^"]).trimmingCharacters(in: .newlines)
            _ = try remote(["update-ref", ref, moved])
            shell.retryCloudCleanups()
            harness.waitUntil("the changed lease refused deletion") { !shell.cloudCleanupRunning }
            XCTAssertEqual(try remote(["rev-parse", ref]).trimmingCharacters(in: .newlines), moved)
            XCTAssertEqual(shell.pendingCloudCleanups, saved)
            _ = try remote(["update-ref", ref, expected])
            shell.retryCloudCleanups()
            harness.waitUntil("the leased branch deleted") { shell.pendingCloudCleanups.isEmpty && !shell.cloudCleanupRunning }
            XCTAssertEqual(try remote(["for-each-ref", "--format=%(refname)", ref]), "")
            XCTAssertNil(Persistence.load()?.pendingCloudCleanups)
            XCTAssertEqual(harness.terminalRestarts.count, 2)
        }
    }

    func testResumeHereTwiceAsksOnce() throws {
        try withClaudeTask { harness, task, cloud, _, worker in
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
            cloud.holdsOn = true
            harness.restartedAgent = worker.command(named: "claude")
            harness.shell.resumeHere(task)
            harness.shell.resumeHere(task)
            XCTAssertEqual(harness.shell.toast?.message, "This task is already coming back.")
            harness.waitUntil("asked back") { task.cloudTask?.returning == true }
            XCTAssertEqual(cloud.requests, 1)
            XCTAssertEqual(harness.shell.cloudLine(task)?.headline, "Coming back")
            cloud.holdsOn = false
            harness.waitUntil("the task back", timeout: 15) { task.cloudTask == nil }
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.waitUntil("Claude resumed here") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
        }
    }

    /// No origin and no GitHub token: the code goes through the server and
    /// comes back with the commits made online, after a lost answer too.
    func testARepositoryWithoutOriginGoesThroughTheServerAndComesBack() throws {
        try withClaudeTask(repo: "repo") { harness, task, cloud, transcript, worker in
            let shell = harness.shell
            let git = { (args: [String]) in try BoardConfigSuggestionsTests.git(args, at: task.cwd) }
            _ = try? git(["remote", "remove", "origin"])
            let exclude = URL(fileURLWithPath: try git(["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"]).trimmingCharacters(in: .newlines))
            try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(".env\n".utf8).write(to: exclude)
            try Data("TOKEN=1\n".utf8).write(to: URL(fileURLWithPath: task.cwd + "/.env"))
            let head = try git(["rev-parse", "HEAD"])
            shell.sendOnline(task)
            harness.waitUntil("the repository online") { task.cloudTask?.id != nil && shell.cloudMoves[task.id] == nil }
            let details = try XCTUnwrap(harness.alertDetails.last)
            XCTAssertTrue(details.contains("Nothing goes to GitHub or origin"), details)
            XCTAssertEqual(task.cloudTask?.transport, .repository)
            let sent = try XCTUnwrap(cloud.imports.first)
            XCTAssertEqual(sent["workspace"] as? [String: String], ["kind": "folder"])
            XCTAssertEqual(try git(["rev-parse", "HEAD"]), head, "nothing committed here")
            shell.workspaceStore.selectWorkspace(id: task.id)
            XCTAssertTrue(shell.cloudPaletteActions().contains { $0.title == "Resume Task Here" && $0.subtitle == task.title })

            // Online, as nirux-cloud's runner does: the folder unpacked, worked on, packed whole.
            cloud.handBack = { session in
                let online = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
                let tar = { (arguments: [String], input: Data?) -> Data in
                    BoundedProcess.run(executableURL: URL(fileURLWithPath: "/usr/bin/tar"), arguments: arguments,
                                       currentDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory()), standardInput: input,
                                       timeout: 60, captureStandardError: true)?.standardOutput ?? Data()
                }
                try? FileManager.default.createDirectory(atPath: online, withIntermediateDirectories: true)
                _ = tar(["-xzf", "-", "-C", online], (session["archive"] as? String).flatMap { Data(base64Encoded: $0) })
                _ = try? BoardConfigSuggestionsTests.git(["add", "notes.md"], at: online)
                _ = try? BoardConfigSuggestionsTests.git(["commit", "--quiet", "-m", "Work done online"], at: online)
                try? Data("done online\n".utf8).write(to: URL(fileURLWithPath: online + "/result.md"))
                session["transcript"] = "{\"turn\":1}\n{\"turn\":2}\n"
                session["archive"] = tar(["-czf", "-", "-C", online, "."], nil).base64EncodedString()
            }
            // Nirux quit while bringing it back: the row says so.
            task.cloudTask?.returning = true
            XCTAssertEqual(shell.cloudLine(task)?.text, "Coming back · interrupted")
            XCTAssertEqual(shell.cloudLine(task)?.action, "Resume Here")
            cloud.loseSessionOnce = true
            shell.resumeHere(task)
            harness.waitUntil("the lost answer") { shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(shell.cloudLine(task)?.headline, "Couldn’t come back")
            XCTAssertEqual(shell.cloudLine(task)?.action, "Retry")
            XCTAssertEqual(task.columns.first?.cloudOverlay?.actionButton.title, "Retry")
            XCTAssertEqual(try git(["rev-parse", "HEAD"]), head, "nothing changed here")

            harness.restartedAgent = worker.command(named: "claude")
            shell.resumeHere(task)
            harness.waitUntil("the task back") { task.cloudTask == nil }
            XCTAssertEqual(try git(["log", "-1", "--format=%s"]), "Work done online\n")
            XCTAssertEqual(try git(["status", "--porcelain"]), "?? .claude-handover.md\n?? result.md\n", "untracked as it was")
            XCTAssertEqual(try String(contentsOfFile: task.cwd + "/.env", encoding: .utf8), "TOKEN=1\n")
            XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "{\"turn\":1}\n{\"turn\":2}\n")
            XCTAssertNil(task.columns.first?.cloudOverlay)
            harness.waitUntil("the snapshot released") { (try? git(["for-each-ref", "refs/nirux"])) == "" }
        }
    }

    /// Under the cover, no key reaches the terminal that sent the task: its
    /// shell would start a second copy of the agent.
    func testTheCoverKeepsKeysFromTheSendersTerminal() throws {
        try withClaudeTask { harness, task, _, _, _ in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            harness.restartedAgent = standIn.command(named: "stand-in")
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
            let column = try XCTUnwrap(task.columns.first)
            harness.waitUntil("a reader in the sender's terminal") {
                column.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == "stand-in"
            }
            harness.shell.switchToWorkspace(try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task }), column: 0)
            harness.shell.updateSidebar()
            XCTAssertNotNil(column.cloudOverlay)
            try harness.withApp {
                harness.press("x", keyCode: 0x07, [])
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                XCTAssertEqual(standIn.input, "", "the cover took it")
                column.showCloud(nil, onAction: {}, onOpenPage: {})
                harness.press("y", keyCode: 0x10, [])
                harness.waitUntil("a key once the cover is down") { standIn.input == "y" }
            }
        }
    }

    func testLiveJournalRefreshesAWaitAndStopsWithTheTask() throws {
        try withClaudeTask { harness, task, cloud, _, _ in
            let shell = harness.shell
            let (messages, input) = AsyncStream<String>.makeStream()
            defer { input.finish() }
            cloud.live = true
            input.onTermination = { result in
                if case .cancelled = result { Task { @MainActor in cloud.readerCancelled = true } }
            }
            harness.shell.sideEffects.cloudLive = { _, _, receive in
                for await text in messages { try await receive(text) }
            }
            shell.sendOnline(task)
            harness.waitUntil("journal read on the Mac") {
                guard let id = task.cloudTask?.id else { return false }
                return shell.cloudJournalRead[id]?.seq == 2 && !shell.cloudNewsReading && shell.cloudWatches[Self.server] != nil
            }
            let id = try XCTUnwrap(task.cloudTask?.id)
            cloud.written.append(("wait.opened", ["wait": "turn-1"]))
            for (index, type) in ["task.created", "agent.session", "wait.opened"].enumerated() {
                input.yield(#"{"type":"entry","entry":{"taskId":"\#(id)","seq":\#(index + 1),"type":"\#(type)"}}"#)
            }
            harness.waitUntil("a live signal re-reads the new wait") {
                shell.cloudJournalRead[id]?.seq == 3 && !shell.cloudNewsReading && !shell.cloudStatusesRefreshing && !shell.cloudLivePending
            }
            shell.sideEffects.cloudToken = { _ in nil }
            shell.refreshCloudStatuses()
            harness.waitUntil("the token was removed") {
                !shell.cloudStatusesRefreshing && shell.cloudWatches.isEmpty
            }
            harness.waitUntil("the socket was cancelled") { cloud.readerCancelled }
        }
    }

    // MARK: - Helpers

    /// A task the server runs gives the banner a task here gives for each
    /// wait its journal opens and leaves open until Nirux reads it, naming
    /// the task and nothing its agent said. With "Alert only when Claude
    /// asks something", a turn Sonnet reads as done stays quiet. Once asked
    /// back, it is no longer read.
    func testATaskOnlineAlertsWhenItsAgentNeedsYou() throws {
        try withClaudeTask { harness, task, cloud, _, worker in
            let asks = { (wait: String) -> FakeCloud.Written in
                ("permission.requested", ["requestId": wait, "tool": "Bash", "summary": "git push"])
            }
            let said = { (text: String) -> FakeCloud.Written in ("message", ["from": "agent", "text": text]) }
            let turnEnd = { (wait: String) -> FakeCloud.Written in ("wait.opened", ["wait": wait]) }
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
            let id = try XCTUnwrap(task.cloudTask?.id)
            let notifier = NiruxNotifier.shared
            let (deliver, classifier) = (notifier.deliver, AgentHookCenter.shared.turnEndClassifier)
            defer { (notifier.deliver, AgentHookCenter.shared.turnEndClassifier) = (deliver, classifier) }
            AgentHookCenter.shared.turnEndClassifier = nil
            var banners: [String] = []
            notifier.isAvailable = true
            notifier.deliver = { request in
                XCTAssertEqual(request.content.userInfo["workspaceID"] as? String, task.id, "a click shows the task")
                banners.append([request.content.title, request.content.subtitle, request.content.body].joined(separator: " | "))
            }
            @MainActor func read(_ written: FakeCloud.Written...) {
                cloud.written += written
                harness.waitUntil("the journal read to its end") {
                    harness.shell.refreshCloudStatuses()
                    return harness.shell.cloudJournalRead[id]?.seq == 2 + cloud.written.count
                }
            }

            read()
            read(asks("p1"))
            harness.waitUntil("the permission's banner") { banners.count == 1 }
            read(said("Shall I merge #12?"), turnEnd("turn-1"))
            harness.waitUntil("the turn's banner") { banners.count == 2 }
            AgentHookCenter.shared.turnEndClassifier = ReadsTurnEnds()
            read(said("Merged."), turnEnd("turn-2"))
            read(turnEnd("turn-3"))
            harness.waitUntil("the banner of a turn that said nothing") { banners.count == 3 }
            read(said("Shall I deploy?"), turnEnd("turn-4"))
            harness.waitUntil("the question's banner") { banners.count == 4 }
            read(said("Ready?"), turnEnd("turn-5"), ("wait.closed", ["wait": "turn-5"]))
            cloud.reachable = false
            harness.waitUntil("a failed reading") {
                harness.shell.refreshCloudStatuses()
                return harness.shell.cloudStatuses[id] == nil
            }
            cloud.reachable = true
            read(said("Ship it?"), turnEnd("turn-6"))
            harness.waitUntil("the banner after a failed reading") { banners.count == 5 }

            cloud.holdsOn = true
            harness.restartedAgent = worker.command(named: "claude")
            harness.shell.resumeHere(task)
            harness.waitUntil("asked back, no reading on its way") {
                task.cloudTask?.returning == true && !harness.shell.cloudStatusesRefreshing && !harness.shell.cloudNewsReading
            }
            let reading = harness.shell.cloudJournalRead[id]
            cloud.written.append(asks("p2"))
            var refreshed = false
            harness.waitUntil("a refresh once asked back") {
                guard !harness.shell.cloudStatusesRefreshing, !harness.shell.cloudNewsReading else { return false }
                if refreshed { return true }
                harness.shell.refreshCloudStatuses()
                refreshed = harness.shell.cloudStatusesRefreshing
                return false
            }
            XCTAssertEqual(harness.shell.cloudJournalRead[id], reading, "not read once asked back")
            XCTAssertEqual(banners, [
                "claude on nirux.example.com needs permission |  | Review invoices",
                "claude on nirux.example.com finished its turn |  | Review invoices",
                "claude on nirux.example.com finished its turn |  | Review invoices",
                "claude on nirux.example.com asks you something |  | Review invoices",
                "claude on nirux.example.com asks you something |  | Review invoices"
            ], "none for the done turn nor the one answered in time")
            cloud.holdsOn = false
            harness.waitUntil("the task back", timeout: 15) { task.cloudTask == nil }
        }
    }

    /// A wait read as the task is asked back, or that Sonnet still reads then, gives no banner, and the next reading does should the
    /// server keep the task. So does one after a return a quit cut.
    func testAWaitReadWhileAskedBackAlertsOnceTheServerKeepsTheTask() throws {
        try withClaudeTask { harness, task, cloud, _, _ in
            let shell = harness.shell, notifier = NiruxNotifier.shared
            let (deliver, classifier) = (notifier.deliver, AgentHookCenter.shared.turnEndClassifier)
            defer { (notifier.deliver, AgentHookCenter.shared.turnEndClassifier) = (deliver, classifier) }
            var banners = 0
            notifier.isAvailable = true
            notifier.deliver = { _ in banners += 1 }
            shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && shell.cloudMoves[task.id] == nil }
            let id = try XCTUnwrap(task.cloudTask?.id)
            harness.waitUntil("its journal read") { shell.cloudJournalRead[id]?.seq == 2 && !shell.cloudNewsReading }
            cloud.stays = "the server refused it."

            let (reading, sonnet) = (Gate(), Gate())
            shell.sideEffects.cloudTransport = { @MainActor request in
                let answer = try cloud.answer(request)
                if request.url?.lastPathComponent == "journal" { await reading.pass() }
                return answer
            }
            AgentHookCenter.shared.turnEndClassifier = HeldTurnEnds(gate: sonnet)
            let rounds: [(gate: Gate, waits: [FakeCloud.Written])] = [
                (reading, [("permission.requested", ["requestId": "p1", "tool": "Bash", "summary": "git push"])]),
                (sonnet, [("message", ["from": "agent", "text": "Ship it?"]), ("wait.opened", ["wait": "turn-1"])])
            ]
            for (round, (gate, waits)) in rounds.enumerated() {
                gate.isHeld = true
                cloud.written += waits
                cloud.holdsOn = true
                shell.refreshCloudStatuses()
                harness.waitUntil("its wait held") { gate.isWaiting }
                if gate === sonnet {
                    cloud.written.append(("task.status", ["status": "needs-you"]))
                    shell.refreshCloudStatuses()
                    harness.waitUntil("a reading while Sonnet reads") { !shell.cloudStatusesRefreshing && !shell.cloudNewsReading }
                }
                shell.resumeHere(task)
                harness.waitUntil("asked back") { task.cloudTask?.returning == true }
                gate.isHeld = false
                harness.waitUntil("nothing more to read") { !gate.isWaiting && !shell.cloudNewsReading }
                cloud.holdsOn = false
                harness.waitUntil("the server keeps it", timeout: 15) { shell.cloudMoves[task.id] == nil }
                XCTAssertEqual(shell.cloudLine(task)?.text, "Couldn’t come back · the server refused it.")
                XCTAssertEqual(banners, round, "none while it comes back")
                harness.waitUntil("its banner") {
                    shell.refreshCloudStatuses()
                    return banners == round + 1
                }
            }

            task.cloudTask?.returning = true
            cloud.written.append(("permission.requested", ["requestId": "p2", "tool": "Bash", "summary": "git push"]))
            harness.waitUntil("the banner after a return a quit cut") {
                shell.refreshCloudStatuses()
                return banners == 3
            }

            sonnet.isHeld = true
            cloud.written += [("message", ["from": "agent", "text": "Merge it?"]), ("wait.opened", ["wait": "turn-2"])]
            for _ in 1...2 {
                shell.refreshCloudStatuses()
                harness.waitUntil("a reading while Sonnet reads") { sonnet.isWaiting && !shell.cloudStatusesRefreshing && !shell.cloudNewsReading }
            }
            sonnet.isHeld = false
            harness.waitUntil("its wait told") { !sonnet.isWaiting && shell.cloudJournalRead[id]?.seq == 2 + cloud.written.count }
            XCTAssertEqual(banners, 4, "once, however often it is read meanwhile")
        }
    }

    /// The titles of the task row's menu.
    private func menu(of task: WorkspaceState, in harness: UIFlowHarness) -> [String] {
        guard let index = harness.shell.workspaces.firstIndex(where: { $0 === task }) else { return [] }
        return harness.shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil).items.map(\.title)
    }

    /// A task whose worker is a stand-in Claude with a
    /// conversation, on a state where Settings › Nirux Cloud has `server`.
    private func withClaudeTask(
        repo: String = LeadTools.noRepository,
        _ body: (UIFlowHarness, WorkspaceState, FakeCloud, URL, AgentStandIn) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            XCTAssertTrue(Persistence.updateSettings(liveLayout: harness.shell.persistedState()) { $0.cloudServer = Self.server.absoluteString })
            let cloud = FakeCloud()
            harness.shell.sideEffects.cloudToken = { $0 == Self.server ? NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "s3cr3t") : nil }
            harness.shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }

            let lead = try harness.makeLead()
            let worker = AgentStandIn()
            defer { worker.remove() }
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Review invoices", "repo": repo], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Review invoices" })
            try Data("draft\n".utf8).write(to: URL(fileURLWithPath: task.cwd + "/notes.md"))
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            worker.launch(in: column)
            harness.waitUntil("Claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance

            let sessionID = UUID().uuidString.lowercased()
            let home = harness.shell.sideEffects.homeDirectory()
            let transcript = URL(fileURLWithPath: ProjectMemory.configDirectory(home: home, environment: [:]))
                .appendingPathComponent("projects/\(ProjectMemory.encodedProjectName(task.cwd.realPath ?? task.cwd))/\(sessionID).jsonl")
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{\"turn\":1}\n".utf8).write(to: transcript)
            harness.shell.sessionLedger.record(AgentSessionObservation(
                agent: .claude, sessionID: sessionID, event: .userPromptSubmit, source: nil, timestamp: Date().timeIntervalSince1970,
                agentProcess: process, name: nil, cwd: task.cwd, transcriptPath: transcript.path, checkout: nil, pullRequest: nil,
                workspaceID: task.id, workspaceTitle: task.title, agentUUID: try XCTUnwrap(task.columns.first?.agentUUID), columnIndex: 0
            ), spaceID: lead.space)
            XCTAssertTrue(menu(of: task, in: harness).contains("Send Online…"))
            try body(harness, task, cloud, transcript, worker)
        }
    }
}

/// nirux-cloud's API as the hand-off uses it, in memory. Its runner hands
/// a task back as soon as the Mac asks, unless it `holdsOn`.
@MainActor
private final class FakeCloud {
    private var tasks: [String: (title: String, owner: String, wanted: String, session: [String: Any])] = [:]
    private(set) var imports: [[String: Any]] = []
    private(set) var requests = 0
    var sessionIDs: [String] { imports.compactMap { ($0["session"] as? [String: Any])?["id"] as? String } }
    var reachable = true
    var live = false
    var readerCancelled = false
    var beforeImport: (() throws -> Void)?
    var refuseImport: (() -> Void)?
    var hideImport = false
    var duplicateSession = false
    var requestedIDs: [String] = []
    /// The server takes the import, and its answer is lost.
    var loseAnswers = false
    /// The next conversation sent back is lost on the way.
    var loseSessionOnce = false
    var holdsOn = false
    /// Why its runner can't give a task back.
    var stays: String?
    /// What its agent does there.
    var status: String?
    var losesJournal = false
    typealias Written = (type: String, data: [String: Any])
    /// What its runner wrote in a task's journal after the session, oldest first.
    var written: [Written] = []
    /// What Claude did online, before the session goes back.
    var handBack: ((inout [String: Any]) -> Void)?

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard reachable else { throw URLError(.cannotConnectToHost) }
        let url = try XCTUnwrap(request.url)
        let parts = url.path.split(separator: "/").map(String.init)
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        func reply(_ object: Any, status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let method = request.httpMethod ?? "GET"
        if method == "GET", parts == ["protocol"] { return try reply(live ? ["liveMac": "nirux.journal.v2"] : [:]) }
        if method == "GET", parts == ["tasks"] {
            tasks.keys.forEach(settle)
            var listed = tasks.map { ["id": $0.key, "title": $0.value.title, "owner": $0.value.owner, "wanted": $0.value.wanted, "status": status].compactMapValues { $0 } }
            if loseAnswers, let first = listed.first {
                listed = hideImport ? [] : listed
                listed.append(first.merging(["id": "task_other"]) { _, other in other })
            }
            return try reply(listed)
        }
        if method == "POST", parts == ["tasks", "import"] {
            try beforeImport?()
            if let refuseImport { refuseImport(); return try reply(["error": "invalid import"], status: 400) }
            let id = "task_\(String(format: "%010d", imports.count + 1))"
            imports.append(body ?? [:])
            tasks[id] = (body?["title"] as? String ?? "", "cloud", "cloud", body?["session"] as? [String: Any] ?? [:])
            guard !loseAnswers else { throw URLError(.networkConnectionLost) }
            return try reply(["task": ["id": id]], status: 201)
        }
        guard parts.count == 3, parts[0] == "tasks" else { return try reply(["error": "not found"], status: 404) }
        let id = parts[1]
        if method == "GET", parts[2] == "journal" {
            guard !losesJournal else { throw URLError(.timedOut) }
            let session = id == "task_other" && !duplicateSession ? "unrelated" : sessionIDs.first ?? ""
            let after = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value.flatMap(Int.init) ?? 0
            let entries = [["seq": 2, "type": "agent.session", "data": ["id": session]]]
                + written.enumerated().map { ["seq": 3 + $0.offset, "type": $0.element.type, "data": $0.element.data] as [String: Any] }
            return try reply(entries.filter { $0["seq"] as? Int ?? 0 > after })
        }
        if method == "POST", parts[2] == "request" {
            requestedIDs.append(id)
            requests += 1
            tasks[id]?.wanted = "mac"
            let asked = 3 + written.count
            written.append(("owner.requested", ["side": "mac"]))
            settle(id)
            return try reply(["seq": asked])
        }
        guard method == "GET", parts[2] == "session", let task = tasks[id], task.owner == "mac" else {
            return try reply(["error": "not the owner"], status: 409)
        }
        if loseSessionOnce {
            loseSessionOnce = false
            throw URLError(.networkConnectionLost)
        }
        return try reply(["session": task.session])
    }

    /// The runner stops the agent and hands the task over once asked.
    private func settle(_ id: String) {
        guard !holdsOn, var task = tasks[id], task.wanted == "mac", task.owner == "cloud" else { return }
        if let stays {
            tasks[id]?.wanted = "cloud"
            return written.append(("handover.failed", ["reason": stays]))
        }
        handBack?(&task.session)
        task.owner = "mac"
        tasks[id] = task
    }
}

/// Holds what comes while it `isHeld`.
@MainActor
private final class Gate {
    var isHeld = false
    private(set) var isWaiting = false

    func pass() async {
        isWaiting = isHeld
        while isHeld { try? await Task.sleep(for: .milliseconds(5)) }
        isWaiting = false
    }
}

private struct HeldTurnEnds: TurnEndClassifier {
    let gate: Gate

    func classify(_ message: String) async -> TurnEndVerdict {
        await gate.pass()
        return .asks(nil)
    }
}

/// Sonnet as the test needs it: a message ending on a period needs nothing,
/// one about deploying asks, any other it can't read.
private struct ReadsTurnEnds: TurnEndClassifier {
    func classify(_ message: String) async -> TurnEndVerdict {
        if message.hasSuffix(".") { return .done }
        return message.contains("deploy") ? .asks(nil) : .unknown
    }
}
