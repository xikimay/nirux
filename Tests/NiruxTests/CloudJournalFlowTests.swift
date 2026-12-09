import XCTest
@testable import Nirux

/// A space with "Show tasks in Nirux Cloud" on keeps each Claude task's
/// journal on the server: where its Claude stands, what it says at a turn's
/// end, and that turn's end as a wait any screen answers, the answer typed
/// at Claude's prompt. Off, nothing leaves the Mac.
@MainActor
final class CloudJournalFlowTests: XCTestCase {
    private static let server = URL(string: "https://nirux.example.com")!

    func testNothingLeavesTheMacUntilItsSpaceShowsItsTasks() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            for _ in 0..<3 { shell.syncCloudJournals(snapshot: harness.shownReading()) }
            XCTAssertTrue(shell.cloudJournalCenter.tokens.isEmpty, "off by default: no token read")
            XCTAssertTrue(shell.cloudJournalCenter.performing.isEmpty && shell.cloudJournalCenter.protocolRequests.isEmpty, "nothing asked")
            XCTAssertNil(task.cloudJournal)
            XCTAssertFalse(AgentHookCenter.shared.journalsFinalMessages, "final messages still dropped")

            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let toggle = try XCTUnwrap(shell.spaceSettings).defaults.cloudSwitch
            toggle.state = .on
            toggle.sendAction(toggle.action, to: toggle.target)
            sync(harness, until: "its status on the server") { cloud.entries.contains { $0.type == "task.status" } }
            XCTAssertEqual(cloud.started.map(\.title), [task.title])
            XCTAssertEqual(cloud.started.map(\.owner), ["mac"])
            XCTAssertTrue(AgentHookCenter.shared.journalsFinalMessages)

            harness.shell.saveState()
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal)
            XCTAssertEqual(saved.server, Self.server)
            XCTAssertEqual(saved.line.taskID, cloud.started.first?.id, "a relaunch goes on with the same task")
        }
    }

    func testAServerFromBeforeMacTasksShowsNone() throws {
        try withClaudeTask { harness, task, cloud, _ in
            cloud.version = 1
            try show(task, true)
            sync(harness, until: "the server's protocol") { harness.shell.cloudJournalCenter.protocols[Self.server] == 1 }
            sync(harness, until: "a heartbeat after") { true }
            let center = harness.shell.cloudJournalCenter
            XCTAssertTrue(center.protocolRequests.isEmpty, "not asked again")
            XCTAssertEqual(cloud.requests, ["GET /protocol"])
            XCTAssertNil(task.cloudJournal)
            XCTAssertFalse(AgentHookCenter.shared.journalsFinalMessages, "final messages still dropped")
            harness.shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let note = try XCTUnwrap(harness.shell.spaceSettings).defaults.cloudProblemLabel
            XCTAssertTrue(note.stringValue.contains("update nirux-cloud"), note.stringValue)

            cloud.version = 2
            let app = NiruxApp()
            app.shell = harness.shell
            app.noteCloudCheck(CloudCheck(server: Self.server, outcome: "Connected"))
            XCTAssertNil(center.protocols[Self.server])
            sync(harness, until: "the upgraded server receives the task") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    func testAProtocolReplyPredatingTestConnectionCannotDelayTheUpgrade() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    let reply = try cloud.answer(request)
                    if request.url?.path == "/protocol", cloud.version == 1 {
                        cloud.version = 2
                        app.noteCloudCheck(CloudCheck(server: server, outcome: "Connected"))
                    }
                    return reply
                }
            }
            cloud.version = 1
            try show(task, true)
            sync(harness, until: "the task shown after the stale reply") { cloud.entries.contains { $0.type == "task.status" } }
            XCTAssertEqual(center.protocols[server], 2)
            XCTAssertNil(center.retryAt[server.absoluteString])
        }
    }

    func testAnAnswerFromAnyScreenIsTypedAtClaudesPrompt() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            XCTAssertEqual(cloud.entries.filter { $0.type == "message" }.map { $0.fields["text"] as? String }, ["Shall I renew it?"])

            cloud.answer(" /clear", to: wait)
            cloud.answer("!rm -rf build", to: wait)
            cloud.answer("& fix the tests", to: wait)
            cloud.answer("\u{FEFF}!rm -rf build", to: wait)
            cloud.answer("＃ remember this", to: wait)
            let answer = cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "the answer typed") { worker.input.contains("Yes, renew it") }
            XCTAssertFalse(["/clear", "rm -rf", "fix the tests", "remember this"].contains(where: worker.input.contains), "commands never typed: \(worker.input)")
            sync(harness, until: "its wait closed by that answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] as? Int == answer }
            }
            for _ in 0..<3 { harness.shell.syncCloudJournals(snapshot: harness.shownReading()) }
            XCTAssertEqual(worker.input.components(separatedBy: "Yes, renew it").count, 2, "typed once")
        }
    }

    /// The user's draft at Claude's prompt holds an answer; the prompt the
    /// user then sends leaves that turn's end, its answer never delivered.
    func testTheUsersDraftHoldsAnAnswerUntilClaudeMovesOn() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            pty.sendRaw("half a prompt")
            harness.waitUntil("the draft") { pty.hasPromptDraft }
            let answer = cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "the answer read") { task.cloudJournal?.line.runner?.toGive.map(\.seq) == [answer] }
            sync(harness, until: "a heartbeat with the answer read") { true }
            XCTAssertFalse(worker.input.contains("Yes, renew it"), worker.input)

            try hook(.userPromptSubmit, of: column, in: harness.shell)
            sync(harness, until: "its wait closed, nothing delivered") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
            }
            XCTAssertFalse(worker.input.contains("Yes, renew it"), worker.input)
        }
    }

    func testTurningTheSwitchOffClosesItsQuestion() throws {
        try leavingThePage { _, task, _ in try show(task, false) }
    }

    func testClosingATaskClosesItsQuestion() throws {
        try leavingThePage { harness, task, _ in try close(task, harness) }
    }

    /// Its journal goes on once the server is back, after a relaunch.
    func testATaskClosedWhileTheServerIsOutSaysSoAfterARelaunch() throws {
        try leavingThePage { harness, task, cloud in
            let center = harness.shell.cloudJournalCenter
            center.retryDelay = 0
            cloud.isDown = true
            try close(task, harness)
            sync(harness, until: "a try while the server is out") { cloud.missed > 0 }
            harness.shell.saveState()
            center.retiring = try XCTUnwrap(Persistence.load()?.retiringCloudJournals).elements.map(\.relaunched)
            center.tokens[Self.server]?.readAt = .distantPast
            let token = harness.shell.sideEffects.cloudToken
            harness.shell.sideEffects.cloudToken = { _ in throw CocoaError(.fileReadUnknown) }
            sync(harness, until: "a heartbeat while the Keychain can't answer") { true }
            XCTAssertEqual(center.retiring.count, 1, "kept")
            harness.shell.sideEffects.cloudToken = token
            cloud.isDown = false
        }
    }

    /// A token Access turns down stops the space's tasks and says so by the
    /// switch; they go on once Settings holds another.
    func testATokenTurnedDownWaitsForAnother() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            _ = try question(in: task, harness, cloud)
            cloud.turnsTokensDown = true
            try hook(.userPromptSubmit, of: try XCTUnwrap(task.columns.first), in: shell)
            sync(harness, until: "the token turned down") { center.turnedDown[Self.server] != nil }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertTrue(center.performing.isEmpty, "nothing sent with it")
            XCTAssertFalse(AgentHookCenter.shared.journalsFinalMessages, "final messages dropped meanwhile")
            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let note = try XCTUnwrap(shell.spaceSettings).defaults.cloudProblemLabel
            XCTAssertFalse(note.isHidden)
            XCTAssertTrue(note.stringValue.contains("turned the token down"), note.stringValue)

            cloud.turnsTokensDown = false
            shell.sideEffects.cloudToken = { $0 == Self.server ? NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "n3w") : nil }
            center.tokens[Self.server]?.readAt = .distantPast
            sync(harness, until: "Claude working on the server") {
                cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "working"
            }
            XCTAssertNil(center.turnedDown[Self.server])
        }
    }

    func testARefusalBelongsToTheClientThatSentTheRequest() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let old = try XCTUnwrap(try shell.sideEffects.cloudToken(server))
            let new = NiruxCloud.ServiceToken(clientID: "maple.access", clientSecret: "replacement")
            shell.sideEffects.cloudTransport = { [weak shell] request in
                try await MainActor.run {
                    let id = request.value(forHTTPHeaderField: "CF-Access-Client-Id")
                    if request.url?.path == "/tasks" {
                        // The start succeeds with the old client. Its chained write still uses that client.
                        shell?.sideEffects.cloudToken = { $0 == server ? new : nil }
                    } else if request.httpMethod == "POST" {
                        cloud.turnsTokensDown = id == old.clientID
                        if !cloud.turnsTokensDown { XCTAssertEqual(id, new.clientID) }
                    }
                    return try cloud.answer(request)
                }
            }
            try show(task, true)
            sync(harness, until: "the task start is in flight") { center.performing.contains(task.cloudJournal?.line.key.uuidString ?? "") }
            harness.waitUntil("the chained write refused") { center.turnedDown[server] != nil }
            XCTAssertEqual(center.turnedDown[server]?.token, old)
            XCTAssertEqual(try center.tokens[server]?.answer.get(), old)
            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            XCTAssertTrue(try XCTUnwrap(shell.spaceSettings).defaults.cloudProblemLabel.isHidden, "Settings already holds the replacement")
            center.tokens[server]?.readAt = .distantPast
            sync(harness, until: "the replacement token writes the status") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    func testAProtocolRefusalBelongsToTheTokenSent() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let old = try XCTUnwrap(try shell.sideEffects.cloudToken(server))
            let new = NiruxCloud.ServiceToken(clientID: "maple.access", clientSecret: "replacement")
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    cloud.turnsTokensDown = request.value(forHTTPHeaderField: "CF-Access-Client-Id") == old.clientID
                    if cloud.turnsTokensDown { center.tokens[server] = (.success(new), Date()) }
                    return try cloud.answer(request)
                }
            }
            try show(task, true)
            shell.syncCloudJournals(snapshot: harness.shownReading())
            harness.waitUntil("the protocol refused") { center.turnedDown[server] != nil }
            XCTAssertEqual(center.turnedDown[server]?.token, old)
            sync(harness, until: "the task shown with the replacement token") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    func testCloudAnswerAfterClosingVimWithAnUnchangedPrompt() throws {
        try returningToPrompt(shortcut: 7)
    }

    func testCloudAnswerAfterForegroundingAnUnchangedPrompt() throws {
        try returningToPrompt(shortcut: 26)
    }

    func testAnEditedPromptShowsWhyTheCloudAnswerWaitsUntilCleared() throws {
        try returningToPrompt(shortcut: 7, edit: "Save my draft")
    }

    func testAWhitespaceDraftHoldsTheCloudAnswerUntilCleared() throws {
        try returningToPrompt(shortcut: 7, edit: " ")
    }

    func testLeavingVimWithOnlyTheOldEmptyScreenHoldsTheAnswerUntilRedrawn() throws {
        try returningToPrompt(shortcut: 7, edit: "stale frame")
    }

    func testAnUnrecognizedPromptShowsWhyTheCloudAnswerWaitsForARedraw() throws {
        try returningToPrompt(shortcut: 7, edit: "unknown frame")
    }

    func testAPreexistingDraftHoldsTheCloudAnswerUntilCleared() throws {
        try returningToPrompt(shortcut: 7, initial: "Existing draft")
    }

    private func returningToPrompt(shortcut: UInt8, initial: String = "", edit: String? = nil) throws {
        try withClaudeTask(workerCommand: promptCommand) { harness, task, cloud, worker in
            let index = try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task })
            harness.shell.switchToWorkspace(index)
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let screen = { pty.terminalSession.readViewportText() ?? "" }
            harness.waitUntil("Claude's empty prompt") { screen().contains("? for shortcuts") && !pty.hasPromptDraft }
            if !initial.isEmpty {
                pty.sendRaw(initial)
                harness.waitUntil("the original draft") { screen().contains("❯\u{A0}" + initial) && pty.hasPromptDraft }
            }
            let answer = cloud.answer("Renew it", to: wait)
            waitForAnswer(answer, in: task, harness)
            pty.sendRaw(Data([shortcut]))
            if shortcut == 7 {
                harness.waitUntil("the editor shows its draft file") {
                    ProcessSnapshot().tree(of: claude.instance.pid).contains { $0.name == "vim" } && screen().contains(".draft")
                }
            } else {
                harness.waitUntil("the shell has the terminal back") {
                    let snapshot = ProcessSnapshot()
                    return snapshot.contains(claude.instance) && pty.foregroundInstance(snapshot: snapshot)?.pid == pty.shellPID
                }
            }
            harness.shell.updateSidebar()
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)
            if shortcut == 26 {
                pty.sendRaw("fg\r")
            } else if let edit {
                pty.sendRaw(":call setline(1, '" + edit + "') | wq\r")
            } else {
                pty.sendRaw(":q!\r")
            }
            let expected = switch edit {
            case "unknown frame": "Waiting for a redraw"
            case "stale frame": "❯\u{A0} "
            default: "❯\u{A0}" + (edit ?? initial)
            }
            harness.waitUntil("Claude's prompt after returning") {
                pty.foregroundProcess(snapshot: ProcessSnapshot()) == claude && screen().contains(expected)
                    && !ProcessSnapshot().tree(of: claude.instance.pid).contains { $0.name == "vim" }
            }
            if edit != nil || !initial.isEmpty {
                sync(harness, until: "the returned screen checked") {
                    pty.cloudPromptReading != nil || worker.input.contains("Renew it")
                }
                let row = harness.shell.sidebarWorkspaceInfo(at: index, columns: [], isActive: true, parentTitle: nil, snapshot: harness.shownReading())
                XCTAssertTrue(row.rowSummary.status.text.contains("Cloud answer waits for an empty prompt"), row.rowSummary.status.text)
                XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)
                XCTAssertFalse(worker.input.contains("Renew it"))
                pty.sendRaw(Data([21]))
            }
            sync(harness, until: "the returning empty prompt receives the answer") { worker.input.contains("Renew it") }
            sync(harness, until: "the answer closes its wait") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
        }
    }

    private func promptCommand(_ worker: AgentStandIn) -> String {
        let reader = #"""
        use utf8;
        binmode STDOUT, ":encoding(UTF-8)";
        STDOUT->autoflush(1);
        open(my $log, ">", $ARGV[0]) or die $!;
        $log->autoflush(1);
        my $file = "$ARGV[0].draft";
        my $draft = "";
        sub draw {
            my $border = "─" x 24;
            print "\e[2J\e[H", $draft eq "unknown frame" ? "❯\x{a0} \r\nWaiting for a redraw" : "$border\r\n❯\x{a0}$draft \r\n$border\r\n? for shortcuts";
        }
        draw();
        while (sysread(STDIN, my $key, 1)) {
            print $log $key;
            if ($key eq "\x07") {
                open(my $out, ">", $file) or die $!;
                print $out $draft;
                close($out);
                system("/usr/bin/vim", "-Nu", "NONE", "-i", "NONE", "-n", $file);
                open(my $in, "<", $file) or die $!;
                chomp($draft = <$in> // "");
                close($in);
                unlink($file);
            } elsif ($key eq "\x1a") {
                kill "STOP", $$;
            } elsif ($key eq "\x15") {
                $draft = "";
            } else {
                $draft .= $key;
            }
            draw() unless $draft eq "stale frame";
        }
        """#
        return "set +m; stty -icanon -echo -isig min 1 time 0; exec -a claude /usr/bin/perl -e "
            + NiruxShellView.shellQuotedArgument(reader) + " " + NiruxShellView.shellQuotedArgument(worker.received.path)
    }

    func testAnEditorOrSuspendedClaudeKeepsItsQuestion() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(pty.shellPID)
            let answer = cloud.answer("Renew it", to: wait)
            waitForAnswer(answer, in: task, harness)
            harness.waitUntil("Claude could take the answer") { pty.acceptsQuickAnswer(to: pty.agentLastTurnEndedAt, foreground: claude) }
            let held = try XCTUnwrap(task.cloudJournal).line
            let pid = claude.instance.pid
            let editor: pid_t = 999_999
            for (front, group) in [(shellPID, editor), (editor, editor), (pid, pid)] {
                let entries = terminal(shellPID, claude: claude, editor: editor, editorGroup: group, front: front)
                harness.shell.syncCloudJournals(snapshot: ProcessSnapshot(entries: entries))
                XCTAssertEqual(task.cloudJournal?.line, held, "the live wait and pending answer survive")
            }
            sync(harness, until: "Claude back at its prompt receives the answer") { worker.input.contains("Renew it") }
            sync(harness, until: "the wait closed by its answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
        }
    }

    func testSuspendedWorkerKeepsItsQuestionBesideAnotherShellWithoutAMission() throws {
        try withClaudeTask { harness, task, cloud, worker in
            task.beginTask(at: task.cwd, mission: nil)
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(column.pty?.shellPID)
            task.addColumn()
            harness.waitUntil("the second shell running") { task.columns.last?.pty?.shellPID != nil }
            let away = ProcessSnapshot(entries: terminal(shellPID, claude: claude, front: shellPID))
            harness.shell.syncCloudJournals(snapshot: away)
            XCTAssertNil(harness.shell.taskWorker(task, snapshot: away))
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            cloud.answer("Renew it", to: wait)
            sync(harness, until: "the returning worker receives the answer") { worker.input.contains("Renew it") }
        }
    }

    func testAnotherForegroundClaudeCannotTakeTheSuspendedWorkersQuestion() throws {
        try withClaudeTask { harness, task, cloud, worker in
            task.beginTask(at: task.cwd, mission: nil)
            let wait = try question(in: task, harness, cloud)
            let first = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(first.lastForegroundAgent)
            let shellPID = try XCTUnwrap(first.pty?.shellPID)
            task.addColumn()
            let other = try XCTUnwrap(task.columns.last)
            let second = try XCTUnwrap(other.pty)
            harness.waitUntil("the second shell") { second.shellPID != nil }
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            second.sendShellLaunchCommand("(" + standIn.command() + ")")
            harness.waitUntil("Claude in the second column") { second.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
            let otherShell = try XCTUnwrap(second.shellPID)
            let otherClaude = try XCTUnwrap(second.foregroundProcess(snapshot: ProcessSnapshot()))
            let away = ProcessSnapshot(entries: terminal(shellPID, claude: claude, front: shellPID)
                + terminal(otherShell, claude: otherClaude, front: otherClaude.instance.pid))
            XCTAssertTrue(harness.shell.taskWorker(task, snapshot: away) === other)
            harness.shell.syncCloudJournals(snapshot: away)
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            let answer = cloud.answer("Renew it", to: wait)
            sync(harness, until: "the original worker receives its answer") { worker.input.contains("Renew it") }
            sync(harness, until: "A's answer closes A's wait") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
            XCTAssertFalse(standIn.input.contains("Renew it"))
        }
    }

    func testPeerDescriptorsAreReadOnlyForAnAnswerReadyToType() throws {
        try withClaudeTask { harness, task, cloud, worker in
            var checks = 0
            harness.shell.sideEffects.sharesTerminalInput = { snapshot, process in
                checks += 1
                return snapshot.sharesTerminalInput(process)
            }
            let wait = try question(in: task, harness, cloud)
            XCTAssertEqual(checks, 0)
            cloud.answer("Renew it", to: wait)
            sync(harness, until: "the answer typed") { worker.input.contains("Renew it") }
            XCTAssertGreaterThan(checks, 0)
        }
    }

    func testOnlyAPeerReadingTheTerminalHoldsAnAnswer() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipe = folder.appendingPathComponent("control")
        let phase = folder.appendingPathComponent("phase")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let control = try FileHandle(forUpdating: pipe)
        defer { try? control.close() }
        let peer = """
        set +m
        /bin/sh -c 'echo ready > "$1"; read -r line; exec 3</dev/tty; echo editing > "$1"; read -r line; exec 3<&-; echo done > "$1"; read -r line' \
            sh \(NiruxShellView.shellQuotedArgument(phase.path)) < \(NiruxShellView.shellQuotedArgument(pipe.path)) >/dev/null 2>&1 &
        """
        try withClaudeTask(beforeWorker: peer) { harness, task, cloud, worker in
            @MainActor func waitForPeer(_ expected: String) {
                harness.waitUntil("peer " + expected) { (try? String(contentsOf: phase, encoding: .utf8)) == expected + "\n" }
            }
            waitForPeer("ready")
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let snapshot = harness.shownReading()
            let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
            guard !snapshot.sharesTerminalInput(claude.instance) else { return XCTFail("a pipe-only peer must allow delivery") }
            let wait = try question(in: task, harness, cloud)
            let answer = cloud.answer("Renew it", to: wait)
            waitForAnswer(answer, in: task, harness)
            let shellPID = try XCTUnwrap(pty.shellPID)
            let beforeEditor = ProcessSnapshot(entries: terminal(shellPID, claude: claude, front: claude.instance.pid))
            try control.write(contentsOf: Data("open\n".utf8))
            waitForPeer("editing")
            harness.waitUntil("Claude could take an answer") { pty.acceptsQuickAnswer(to: pty.agentLastTurnEndedAt, foreground: claude) }
            harness.shell.syncCloudJournals(snapshot: beforeEditor)
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer, "an older heartbeat cannot type into the editor")
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer, "the terminal peer holds the answer")
            try control.write(contentsOf: Data("close\n".utf8))
            waitForPeer("done")
            sync(harness, until: "the answer typed with a pipe-only peer") { worker.input.contains("Renew it") }
            try control.write(contentsOf: Data("exit\n".utf8))
        }
    }

    func testResumeWaitsForClaudeToReturnFromTheEditor() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let shell = harness.shell
            harness.waitUntil("the wait written") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertTrue(shell.saveState())
            task.cloudJournal = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal).relaunched
            let column = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(column.pty?.shellPID)
            let editor: pid_t = 999_999
            let entries = terminal(shellPID, claude: claude, editor: editor, editorGroup: editor, front: editor)
            let answer = cloud.answer("Renew it", to: wait)
            shell.readsProcesses = { ProcessSnapshot(entries: entries) }
            shell.syncCloudJournals(snapshot: ProcessSnapshot(entries: entries))
            harness.waitUntil("the resume attempt finished") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertEqual(task.cloudJournal?.line.step, .resume)
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" })
            shell.readsProcesses = { ProcessSnapshot() }
            sync(harness, until: "the saved question answered at Claude's prompt") { worker.input.contains("Renew it") }
            sync(harness, until: "the wait closed by its answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
        }
    }

    func testClaudeLeavingTheProcessTableClosesItsQuestion() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let wait = try question(in: task, harness, cloud)
            let claude = try XCTUnwrap(task.columns.first?.lastForegroundAgent)
            XCTAssertEqual(kill(claude.instance.pid, SIGTERM), 0)
            sync(harness, until: "the question closed and Claude stopped") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
                    && cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    private func waitForAnswer(_ seq: Int, in task: WorkspaceState, _ harness: UIFlowHarness) {
        harness.waitUntil("the answer read and ready for delivery") {
            if task.cloudJournal?.line.runner?.toGive.first?.seq == seq { return true }
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            return false
        }
    }

    private func terminal(_ shell: pid_t, claude: ForegroundProcess, editor: pid_t? = nil, editorGroup: pid_t? = nil, front: pid_t) -> [ProcessSnapshot.Entry] {
        let pid = claude.instance.pid
        return [
            .init(pid: shell, parentPID: 1, processGroupID: shell, terminalForegroundProcessGroupID: front,
                  name: "zsh", startedAt: 1, arguments: ["zsh"]),
            .init(pid: pid, parentPID: shell, processGroupID: pid, terminalForegroundProcessGroupID: front,
                  name: claude.name, startedAt: claude.instance.startedAt, arguments: claude.arguments),
        ] + (editor.map {
            [.init(pid: $0, parentPID: pid, processGroupID: editorGroup ?? $0, terminalForegroundProcessGroupID: front,
                   name: "vim", startedAt: 2, arguments: ["vim"])]
        } ?? [])
    }

    /// An answer is typed only once saved as given: a save that fails holds it.
    func testAnAnswerWaitsUntilItsGivingIsSaved() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let state = Persistence.stateDirectory.path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state) }
            let answer = cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "the answer read") { task.cloudJournal?.line.runner?.toGive.map(\.seq) == [answer] }
            sync(harness, until: "a heartbeat with the answer read") { true }
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.map(\.seq), [answer], "not given")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state)
            sync(harness, until: "the answer typed") { worker.input.contains("Yes, renew it") }
        }
    }

    /// An answer typed stays delivered after a relaunch before the server
    /// heard of it: Claude, gone on, is never offered it again.
    func testAnAnswerTypedStaysDeliveredAfterARelaunch() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            shell.cloudJournalCenter.retryDelay = 0
            let wait = try question(in: task, harness, cloud)
            harness.waitUntil("no request on its way") { shell.cloudJournalCenter.performing.isEmpty }
            // Words still to write when the answer comes don't hold it back.
            let line = try XCTUnwrap(task.cloudJournal).line.after(.agent(.said("Renewing needs your OK.")))
            task.cloudJournal?.line = line
            cloud.losesWaitCloses = true
            let answer = cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "the answer typed") { worker.input.contains("Yes, renew it") }
            try hook(.userPromptSubmit, of: try XCTUnwrap(task.columns.first), in: shell)
            harness.waitUntil("its close lost") { shell.cloudJournalCenter.performing.isEmpty }
            task.cloudJournal = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal).relaunched
            cloud.losesWaitCloses = false
            shell.syncCloudJournals(snapshot: harness.shownReading())
            harness.waitUntil("its journal read back") { task.cloudJournal?.line.runner != nil }
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.map(\.seq), [], "never offered again")
            XCTAssertTrue(cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }, "delivered")
        }
    }

    /// A start whose answer was lost may have made the task: closed, it
    /// still says it stopped there.
    func testATaskWhoseStartWentUnansweredSaysItStopped() throws {
        try withClaudeTask { harness, task, cloud, _ in
            harness.shell.cloudJournalCenter.retryDelay = 0
            cloud.losesStartAnswers = true
            try show(task, true)
            sync(harness, until: "the task made, its answer lost") { !cloud.started.isEmpty }
            try close(task, harness)
            cloud.losesStartAnswers = false
            sync(harness, until: "Claude stopped there") {
                cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    /// The task starts over at once on the server set; the old one hears it
    /// stopped once it answers again.
    func testAnotherServerShowsTheTaskThereAtOnce() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            shell.cloudJournalCenter.retryDelay = 0
            let wait = try question(in: task, harness, cloud)
            let other = URL(string: "https://other.example.com")!
            let otherCloud = JournalCloud()
            let token = NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "s3cr3t")
            shell.sideEffects.cloudToken = { [Self.server, other].contains($0) ? token : nil }
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run { try (request.url?.host == other.host ? otherCloud : cloud).answer(request) }
            }
            cloud.isDown = true
            let app = NiruxApp()
            app.shell = shell
            shell.cloudJournalCenter.protocols[other] = 1
            shell.cloudJournalCenter.retryAt[other.absoluteString] = Date().addingTimeInterval(600)
            XCTAssertTrue(app.writeCloudServer(other))
            sync(harness, until: "its question on the server set") { otherCloud.entries.contains { $0.type == "wait.opened" } }
            XCTAssertEqual(task.cloudJournal?.server, other)
            cloud.isDown = false
            sync(harness, until: "its question closed on the old one, Claude stopped there") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
                    && cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    private func close(_ task: WorkspaceState, _ harness: UIFlowHarness) throws {
        harness.shell.closeWorkspace(at: try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task }))
        harness.waitUntil("the task gone") { !harness.shell.workspaces.contains { $0 === task } }
    }

    /// From "checking the server" on: an answer typed now would start a
    /// turn the move cuts.
    func testSendingATaskOnlineClosesItsQuestion() throws {
        try leavingThePage { harness, task, _ in
            harness.shell.cloudMoves[task.id] = NiruxShellView.CloudMove(direction: .sending(Self.server), step: "checking the server")
        }
    }

    /// A switch whose file can't be read leaves the task as it is.
    func testASwitchThatCantBeReadLeavesTheTaskAsItIs() throws {
        try withClaudeTask { harness, task, cloud, _ in
            _ = try question(in: task, harness, cloud)
            let file = try XCTUnwrap(SpaceDefaultsStore(spaceID: task.profileID)).fileURL
            for contents in [#"{"cloudJournal": "on"}"#, "{"] {
                try Data(contents.utf8).write(to: file)
                for _ in 0..<3 { sync(harness, until: "a heartbeat") { true } }
                XCTAssertNotNil(task.cloudJournal, contents)
                XCTAssertTrue(harness.shell.cloudJournalCenter.retiring.isEmpty, "nothing retiring: \(contents)")
            }
        }
    }

    /// A journal its server can't take for a week goes.
    func testAJournalRetiringForAWeekGoes() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let center = harness.shell.cloudJournalCenter
            _ = try question(in: task, harness, cloud)
            cloud.isDown = true
            try close(task, harness)
            sync(harness, until: "a try while the server is out") { cloud.missed > 0 }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertEqual(center.retiring.count, 1, "kept while the server is out")
            center.retiring[0].retiredAt?.addTimeInterval(-7 * 86_400)
            sync(harness, until: "the journal gone") { center.retiring.isEmpty }
        }
    }

    /// Once `leave` takes the task off the page, its question closes
    /// unanswered, it shows as stopped, and nothing more is written or typed.
    private func leavingThePage(_ leave: (UIFlowHarness, WorkspaceState, JournalCloud) throws -> Void) throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            try leave(harness, task, cloud)
            sync(harness, until: "its question closed unanswered, Claude stopped") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
                    && cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
            let center = harness.shell.cloudJournalCenter
            sync(harness, until: "nothing left to retire") { center.retiring.isEmpty }
            cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertNil(task.cloudJournal)
            XCTAssertTrue(center.performing.isEmpty, "nothing read or written")
        }
    }

    /// Space Settings › Defaults, "Show tasks in Nirux Cloud", for `task`'s space.
    private func show(_ task: WorkspaceState, _ on: Bool) throws {
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: task.profileID))
        var defaults = store.load().defaults
        defaults.cloudJournal = on ? true : nil
        XCTAssertNoThrow(try store.save(defaults).get())
    }

    /// `task`'s Claude ends a turn asking something: its wait on the server.
    private func question(in task: WorkspaceState, _ harness: UIFlowHarness, _ cloud: JournalCloud) throws -> String {
        let shell = harness.shell
        try show(task, true)
        AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
        AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words in
            shell?.cloudJournalSaid(words, by: resolution.column, in: resolution.workspace)
        }
        sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.status" } }

        let column = try XCTUnwrap(task.columns.first)
        column.onAgentAttention = { _ in }
        try hook(.sessionStart, of: column, in: shell)
        try hook(.userPromptSubmit, of: column, in: shell)
        let endedAt = Date().timeIntervalSince1970
        try hook(.stop, of: column, in: shell, saying: "Shall I renew it?", at: endedAt)
        let wait = NiruxShellView.cloudTurnStop(endedAt)
        sync(harness, until: "its question on the server") { cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == wait } }
        return wait
    }

    /// Heartbeats until `done`: the rows read each agent's status, then
    /// the journals sync.
    private func sync(_ harness: UIFlowHarness, until what: String, _ done: @escaping @MainActor () -> Bool) {
        harness.waitUntil(what) {
            harness.shell.updateSidebar()
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            return done()
        }
    }

    /// A hook event of `column`'s Claude, through the app's drain; a turn's end `saying` its last message.
    private func hook(
        _ name: AgentHookEvent.Name, of column: ColumnState, in shell: NiruxShellView, saying message: String? = nil,
        at timestamp: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        let agentUUID = try XCTUnwrap(column.agentUUID)
        let claude = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
        let applied = AgentHookCenter.shared.dispatch(AgentHookEvent(
            kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID, emitterProcess: claude.instance,
            source: name == .sessionStart ? "startup" : nil, finalMessage: message, timestamp: timestamp
        ))
        shell.applyAgentHookEvents([try XCTUnwrap(applied)])
    }

    /// A task whose worker is a stand-in Claude, on a state where
    /// Settings › Nirux Cloud has `server`.
    private func withClaudeTask(beforeWorker: String = "", workerCommand: (AgentStandIn) -> String = { $0.command() }, _ body: (UIFlowHarness, WorkspaceState, JournalCloud, AgentStandIn) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            addTeardownBlock { @MainActor in
                AgentHookCenter.shared.resolver = nil
                AgentHookCenter.shared.onTurnSaid = nil
                AgentHookCenter.shared.journalsFinalMessages = false
            }
            XCTAssertTrue(Persistence.updateSettings(liveLayout: harness.shell.persistedState()) { $0.cloudServer = Self.server.absoluteString })
            let cloud = JournalCloud()
            harness.shell.sideEffects.cloudToken = { $0 == Self.server ? NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "s3cr3t") : nil }
            harness.shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }

            let lead = try harness.makeLead()
            let worker = AgentStandIn()
            defer { worker.remove() }
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Review invoices", "repo": LeadTools.noRepository], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Review invoices" })
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.waitUntil("task shell") { pty.shellPID != nil }
            pty.sendShellLaunchCommand("(\(beforeWorker)\n\(workerCommand(worker)))")
            harness.waitUntil("Claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            try body(harness, task, cloud, worker)
        }
    }
}

/// nirux-cloud's API for tasks a Mac runs, in memory: one key writes one
/// entry.
@MainActor
private final class JournalCloud {
    struct Entry {
        let seq: Int
        let type: String
        let fields: [String: Any]
    }

    var version = 2
    /// Out: each request fails as a lost connection does.
    var isDown = false
    /// The task made, the answer to its start lost on the way.
    var losesStartAnswers = false
    /// Access turns the token down: every request gets a bare 403.
    var turnsTokensDown = false
    /// Each wait.closed write fails as a lost connection does.
    var losesWaitCloses = false
    private(set) var missed = 0
    private(set) var started: [(id: String, title: String, owner: String)] = []
    private(set) var entries: [Entry] = []
    private(set) var requests: [String] = []
    private var keys: [String: Int] = [:]

    /// A screen answers `wait` with `text`; its number.
    @discardableResult
    func answer(_ text: String, to wait: String) -> Int {
        entries.append(Entry(seq: entries.count + 1, type: "message", fields: ["from": "user", "text": text, "answers": wait]))
        return entries.count
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard !isDown else {
            missed += 1
            throw URLError(.notConnectedToInternet)
        }
        let url = try XCTUnwrap(request.url)
        let method = request.httpMethod ?? "GET"
        requests.append("\(method) \(url.path)")
        if turnsTokensDown { return (Data(), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!) }
        let parts = url.path.split(separator: "/").map(String.init)
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        func reply(_ object: Any, status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        func json(_ entry: Entry) -> [String: Any] { ["seq": entry.seq, "type": entry.type, "data": entry.fields] }
        switch (method, parts) {
        case ("GET", ["protocol"]):
            return try reply(["version": version])
        case ("POST", ["tasks"]):
            let id = "task_1"
            if started.isEmpty { started.append((id, body?["title"] as? String ?? "", body?["owner"] as? String ?? "")) }
            if losesStartAnswers { throw URLError(.timedOut) }
            return try reply(["task": ["id": id]], status: 201)
        case ("POST", ["tasks", "task_1", "journal"]):
            let data = try XCTUnwrap(body?["data"] as? [String: Any])
            if losesWaitCloses, data["type"] as? String == "wait.closed" { throw URLError(.networkConnectionLost) }
            let key = try XCTUnwrap(body?["key"] as? String)
            if let seq = keys[key] { return try reply(json(entries[seq - 1])) }
            entries.append(Entry(seq: entries.count + 1, type: try XCTUnwrap(data["type"] as? String), fields: data["data"] as? [String: Any] ?? [:]))
            keys[key] = entries.count
            return try reply(json(entries[entries.count - 1]))
        case ("GET", ["tasks", "task_1", "journal"]):
            let after = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value.flatMap(Int.init) ?? 0
            return try reply(entries.filter { $0.seq > after }.map(json))
        default:
            return try reply(["error": "not found"], status: 404)
        }
    }
}
