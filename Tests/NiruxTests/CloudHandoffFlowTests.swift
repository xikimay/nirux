import XCTest
@testable import Nirux

/// Send Online and Resume Here move a Claude task to Nirux Cloud and back,
/// one copy running at a time: its Claude stops here before the server owns
/// it and starts here again with the conversation the server hands back. A
/// move refused or failed half-way leaves the task running here, its files
/// and conversation as they were.
@MainActor
final class CloudHandoffFlowTests: XCTestCase {
    private static let server = URL(string: "https://nirux.example.com")!

    func testATaskGoesOnlineAndComesBack() throws {
        try withClaudeTask { harness, task, cloud, transcript, worker in
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask != nil }
            XCTAssertEqual(harness.alerts.last, "Send “\(task.title)” online?")
            let details = try XCTUnwrap(harness.alertDetails.last)
            let folder = NiruxShellView.homeAbbreviated(task.cwd, home: harness.shell.sideEffects.homeDirectory())
            XCTAssertTrue(details.contains("Its folder, \(folder): every file but those a .gitignore leaves out, as an archive ("), details)
            XCTAssertTrue(details.contains("), to nirux.example.com."), details)
            XCTAssertTrue(details.contains("Its Claude conversation ("), details)
            XCTAssertEqual(harness.terminalRestarts.first, NiruxShellView.onlineNotice(Self.server))
            harness.waitUntil("Claude stopped here") { pty.foregroundProcess(snapshot: ProcessSnapshot())?.name != "claude" }
            let sent = try XCTUnwrap(cloud.imports.first)
            XCTAssertEqual(sent["title"] as? String, task.title)
            XCTAssertEqual(sent["workspace"] as? [String: String], ["kind": "folder"])
            let session = try XCTUnwrap(sent["session"] as? [String: Any])
            XCTAssertEqual(session["id"] as? String, task.cloudTask?.sessionID)
            XCTAssertEqual(session["transcript"] as? String, "{\"turn\":1}\n")
            XCTAssertNotNil((session["archive"] as? String).flatMap { Data(base64Encoded: $0) })
            XCTAssertEqual(harness.shell.cloudLine(task), "Online on Nirux Cloud")
            let lead = try XCTUnwrap(harness.shell.workspaces.first { $0.isLead })
            let closed = try harness.callLeadTool(
                LeadTools.closeTask, ["task": task.title], from: lead, agentUUID: try XCTUnwrap(lead.leadAgentUUID)
            )
            XCTAssertTrue(closed.isError && closed.text.contains("runs on Nirux Cloud"), closed.text)
            XCTAssertTrue(FileManager.default.fileExists(atPath: task.cwd + "/notes.md"), "its folder stays")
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
            harness.restartedAgent = worker.command(named: "claude")
            harness.shell.resumeHere(task)
            harness.waitUntil("the task back") { task.cloudTask == nil }
            XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "{\"turn\":1}\n{\"turn\":2}\n")
            XCTAssertEqual(try String(contentsOfFile: task.cwd + "/result.md", encoding: .utf8), "done online\n")
            XCTAssertEqual(try String(contentsOfFile: task.cwd + "/notes.md", encoding: .utf8), "draft\n")
            let memory = ProjectMemory.locate(folder: task.cwd, home: harness.shell.sideEffects.homeDirectory(), environment: [:]).directory
            XCTAssertEqual(try String(contentsOf: memory.appendingPathComponent("MEMORY.md"), encoding: .utf8), "- learned online")
            let resumed = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(resumed.contains("--resume") && resumed.contains(cloud.sessionIDs.first ?? "?"), resumed)
            harness.waitUntil("Claude resumed here") { pty.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
            XCTAssertNil(harness.shell.cloudLine(task))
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
            XCTAssertEqual(harness.shell.cloudLine(task), "Going online…")
            harness.shell.sendOnline(task)
            XCTAssertEqual(harness.shell.toast?.message, "This task is already on its way.", "a second Send Online")
            harness.waitUntil("the refusal") { harness.shell.toastGeneration > toasts + 1 }
            XCTAssertTrue(harness.shell.toast?.message.hasPrefix("Couldn’t send the task online:") == true)
            XCTAssertNil(task.cloudTask)
            XCTAssertEqual(harness.terminalRestarts, [], "Claude never stopped")
            XCTAssertEqual(harness.alerts, [], "nothing asked before the server answers")
            XCTAssertTrue(cloud.imports.isEmpty)
        }
    }

    /// The import's answer is lost and the server never got it: Claude runs
    /// here again, on the same conversation, the files as they were.
    func testAFailureHalfWayLeavesTheTaskRunningHere() throws {
        try withClaudeTask { harness, task, cloud, transcript, worker in
            cloud.loseImports = true
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.shell.sendOnline(task)
            // Its look for the task takes 12 s: Claude stops long before.
            harness.waitUntil("Claude stopped") {
                harness.terminalRestarts.count == 1 && pty.foregroundProcess(snapshot: ProcessSnapshot())?.name != "claude"
            }
            harness.restartedAgent = worker.command(named: "claude")
            harness.waitUntil("the failure, now \(harness.shell.toast?.message ?? "")") {
                harness.shell.toast?.message.contains("It runs here again, as it was.") == true
            }
            XCTAssertNil(task.cloudTask)
            XCTAssertEqual(harness.terminalRestarts.count, 2)
            XCTAssertEqual(harness.terminalRestarts.first, NiruxShellView.onlineNotice(Self.server))
            XCTAssertTrue(harness.terminalRestarts.last?.contains("--resume") == true)
            harness.waitUntil("Claude back") { pty.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
            XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "{\"turn\":1}\n")
            XCTAssertEqual(try String(contentsOfFile: task.cwd + "/notes.md", encoding: .utf8), "draft\n")
            XCTAssertTrue(menu(of: task, in: harness).contains("Send Online…"))
        }
    }

    /// The server took the task but its answer was lost: the task it lists
    /// now, by this title, is the one, and Claude stays stopped here.
    func testALostAnswerStillLeavesOneCopy() throws {
        try withClaudeTask { harness, task, cloud, _, _ in
            cloud.loseAnswers = true
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask != nil }
            XCTAssertEqual(task.cloudTask?.id, "task_0000000001")
            XCTAssertEqual(harness.terminalRestarts, [NiruxShellView.onlineNotice(Self.server)], "Claude never restarted here")
        }
    }

    func testResumeHereTwiceAsksOnce() throws {
        try withClaudeTask { harness, task, cloud, _, worker in
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask != nil }
            cloud.holdsOn = true
            harness.restartedAgent = worker.command(named: "claude")
            harness.shell.resumeHere(task)
            harness.shell.resumeHere(task)
            XCTAssertEqual(harness.shell.toast?.message, "This task is already coming back.")
            harness.waitUntil("asked back") { task.cloudTask?.returning == true }
            XCTAssertEqual(cloud.requests, 1)
            XCTAssertEqual(harness.shell.cloudLine(task), "Coming back…")
            cloud.holdsOn = false
            harness.waitUntil("the task back", timeout: 15) { task.cloudTask == nil }
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.waitUntil("Claude resumed here") { pty.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
        }
    }

    // MARK: - Helpers

    /// The titles of the task row's menu.
    private func menu(of task: WorkspaceState, in harness: UIFlowHarness) -> [String] {
        guard let index = harness.shell.workspaces.firstIndex(where: { $0 === task }) else { return [] }
        return harness.shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil).items.map(\.title)
    }

    /// A task without a repository whose worker is a stand-in Claude with a
    /// conversation, on a state where Settings › Nirux Cloud has `server`.
    private func withClaudeTask(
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
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Review invoices", "repo": LeadTools.noRepository], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Review invoices" })
            try Data("draft\n".utf8).write(to: URL(fileURLWithPath: task.cwd + "/notes.md"))
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.waitUntil("task shell") { pty.shellPID != nil }
            pty.sendShellLaunchCommand("(\(worker.command(named: "claude")))")
            harness.waitUntil("Claude") { pty.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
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
    /// The import never reaches the server, and its answer is lost.
    var loseImports = false
    /// The server takes the import, and its answer is lost.
    var loseAnswers = false
    var holdsOn = false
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
        if method == "GET", parts == ["tasks"] {
            tasks.keys.forEach(settle)
            return try reply(tasks.map { ["id": $0.key, "title": $0.value.title, "owner": $0.value.owner, "wanted": $0.value.wanted] })
        }
        if method == "POST", parts == ["tasks", "import"] {
            guard !loseImports else { throw URLError(.networkConnectionLost) }
            let id = "task_\(String(format: "%010d", imports.count + 1))"
            imports.append(body ?? [:])
            tasks[id] = (body?["title"] as? String ?? "", "cloud", "cloud", body?["session"] as? [String: Any] ?? [:])
            guard !loseAnswers else { throw URLError(.networkConnectionLost) }
            return try reply(["task": ["id": id]], status: 201)
        }
        guard parts.count == 3, parts[0] == "tasks" else { return try reply(["error": "not found"], status: 404) }
        let id = parts[1]
        if method == "POST", parts[2] == "request" {
            requests += 1
            tasks[id]?.wanted = "mac"
            settle(id)
            return try reply(["seq": requests])
        }
        guard method == "GET", parts[2] == "session", let task = tasks[id], task.owner == "mac" else {
            return try reply(["error": "not the owner"], status: 409)
        }
        return try reply(["session": task.session])
    }

    /// The runner stops the agent and hands the task over once asked.
    private func settle(_ id: String) {
        guard !holdsOn, var task = tasks[id], task.wanted == "mac", task.owner == "cloud" else { return }
        handBack?(&task.session)
        task.owner = "mac"
        tasks[id] = task
    }
}
