import os
import XCTest
@testable import Nirux

/// The tools server Claude runs for the agents Nirux launches (see
/// NiruxMCPServer): the protocol, the history_search call and its usage
/// log, and the arguments that start it.
final class NiruxMCPServerTests: XCTestCase {
    private var folder = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = try XCTUnwrap(temporaryFolder("nirux-mcp").path.realPath)
    }

    private var context: NiruxMCPServer.Context {
        NiruxMCPServer.Context(
            workingDirectory: folder + "/repo",
            environment: ["NIRUX_PROFILE_ID": "space", "CLAUDE_CODE_SESSION_ID": "current", "NIRUX_AGENT_UUID": "column"],
            stateDirectory: URL(fileURLWithPath: folder + "/state"),
            claudeProjects: URL(fileURLWithPath: folder + "/projects"),
            timeZone: TimeZone(identifier: "UTC") ?? .current
        )
    }

    private func send(_ message: Any, context: NiruxMCPServer.Context? = nil) throws -> [String: Any]? {
        let line = try JSONSerialization.data(withJSONObject: message)
        guard let reply = NiruxMCPServer.reply(to: line, context: context ?? self.context) else { return nil }
        XCTAssertFalse(reply.contains(0x0A), "one message per line")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    private func error(_ reply: [String: Any]?) -> Int? {
        (reply?["error"] as? [String: Any])?["code"] as? Int
    }

    private func result(_ reply: [String: Any]?) -> [String: Any]? {
        reply?["result"] as? [String: Any]
    }

    // MARK: - Protocol

    func testTaskAndSubtaskAdvertiseTheSameLaunchChoices() throws {
        for tools in [LeadTools.definitions, TaskTools.definitions] {
            let tool = try XCTUnwrap(tools.first { $0["name"] as? String == LeadTools.startTask })
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            let fields = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
            XCTAssertEqual(fields["agent"]?["enum"] as? [String], CodingAgent.launchable.map(\.rawValue))
            XCTAssertEqual(fields["model"]?["type"] as? String, "string")
            XCTAssertEqual(schema["required"] as? [String], ["description"])
        }
    }

    /// The train's rules: the Lead merges through it, and a task merges the
    /// base branch only on a conflict, a red train, or what it builds on.
    func testTheMergeRulesReachTheLeadAndTheTasks() {
        let lead = NiruxMCPServer.leadInstructions
        XCTAssertTrue(lead.contains("Merge only via queue_merge, with cadence train"))
        XCTAssertTrue(lead.contains("never tell a task to merge the base branch unless its pull request conflicts, the queue left it "
            + "out of a red train, or it builds on what just landed"))
        XCTAssertTrue(lead.contains("Use standard where the repository can't take a train"))
        XCTAssertTrue(NiruxMCPServer.taskInstructions.contains("To merge your pull request, queue_pull_request, not gh, unless there is no queue. "
            + "Merge the base branch into yours only when it conflicts, the queue left it out of a red train, or you build on what just landed"))
        XCTAssertFalse(LeadTools.afterDescription.contains("merge origin/main"), "tell's after example builds on what landed instead")
    }

    func testTheLeadAndTheTasksLearnToWaitForCIWithTheirTurnOver() {
        XCTAssertTrue(NiruxMCPServer.leadInstructions.contains("Never poll, sleep or wait awake: for CI, call ci_status with wait, not gh, "
            + "then end your turn; for a train, queue_merge's line comes"))
        XCTAssertTrue(NiruxMCPServer.taskInstructions.contains("For CI, use ci_status, not gh. Never wait awake: call it with wait and end your turn"))
    }

    /// The Lead's Claude learns its role from the server, from its
    /// workspace's `NIRUX_LEAD=1`; any other agent doesn't.
    func testOnlyTheLeadGetsTheLeadsRole() throws {
        var lead = context
        lead.environment["NIRUX_LEAD"] = "1"
        let initialize = ["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]] as [String: Any]
        let leads = try XCTUnwrap(result(try send(initialize, context: lead))?["instructions"] as? String)
        XCTAssertTrue(leads.hasPrefix("You are the Lead of this Nirux space."))
        XCTAssertTrue(leads.contains("history_search reads"), "history_search stays")
        XCTAssertTrue(leads.contains("propose_rule"), "it knows when to propose a rule")
        XCTAssertTrue(leads.contains("record_review"), "it records its reviews for the daily pass")
        let queueMerge = try XCTUnwrap(LeadTools.definitions.first { $0["name"] as? String == LeadTools.queueMerge })
        let queueFields = try XCTUnwrap((queueMerge["inputSchema"] as? [String: Any])?["properties"] as? [String: [String: Any]])
        let cadences = try XCTUnwrap(queueFields["cadence"]?["description"] as? String)
        for cadence in MergeQueue.Cadence.allCases {
            XCTAssertTrue(cadences.contains(cadence.toolArgument), "queue_merge says what the \(cadence.title) cadence does")
        }
        XCTAssertLessThanOrEqual(leads.count, 2048, "Claude Code cuts server instructions at 2,048 characters")
        let others = try XCTUnwrap(result(try send(initialize))?["instructions"] as? String)
        XCTAssertFalse(others.contains("Lead"))
        // A workspace's agent learns its task tools; one that can't name its
        // workspace, the skill; the Lead neither: it starts tasks with its own.
        var task = context
        task.environment["NIRUX_WORKSPACE_ID"] = "workspace"
        task.environment["NIRUX_LAUNCH_ID"] = "launch"
        let tasks = try XCTUnwrap(result(try send(initialize, context: task))?["instructions"] as? String)
        XCTAssertTrue(tasks.contains(NiruxMCPServer.taskInstructions))
        XCTAssertFalse(tasks.contains("Lead"))
        XCTAssertTrue(others.contains(NiruxMCPServer.skillInstructions))
        XCTAssertFalse(others.contains(NiruxMCPServer.taskInstructions))
        for extra in [NiruxMCPServer.taskInstructions, NiruxMCPServer.skillInstructions] {
            XCTAssertFalse(leads.contains(extra))
        }
        // All learn that the binary starts no task.
        for text in [leads, tasks, others] {
            XCTAssertTrue(text.contains("binary ($NIRUX_CLI_PATH) starts no task"))
            XCTAssertLessThanOrEqual(text.count, 2048)
        }
    }

    /// "Lead and team" off: a task's agent gets what it has in its terminal, the searches and their instructions. One
    /// started while the team was on keeps following its sub-tasks, and is told why the tools that start new work do
    /// nothing. On, the same bytes as a space without the key.
    func testATaskInASpaceWithoutItsTeamGetsNeitherItsToolsNorItsInstructions() throws {
        var task = context
        task.environment["NIRUX_WORKSPACE_ID"] = "workspace"
        task.environment["NIRUX_LAUNCH_ID"] = "launch"
        task.leadTimeout = 0.1
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space", stateDirectory: task.stateDirectory))
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let initialize: [String: Any] = ["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]]
        let list: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        func payload() throws -> Data {
            try [initialize, list].map { try XCTUnwrap(NiruxMCPServer.reply(to: JSONSerialization.data(withJSONObject: $0), context: task)) }
                .reduce(Data(), +)
        }
        let everything = #""tasksManageSpaces": true, "dayPlan": true"#
        try Data("{\(everything)}".utf8).write(to: store.fileURL)
        let withoutKey = try payload()
        for name in [LeadTools.startTask, LeadTools.createSpace, PlanTools.taskSteps] {
            XCTAssertTrue(String(decoding: withoutKey, as: UTF8.self).contains("\"\(name)\""), name)
        }
        try Data(#"{"team": true, \#(everything)}"#.utf8).write(to: store.fileURL)
        XCTAssertEqual(try payload(), withoutKey)

        try Data(#"{"team": false, \#(everything)}"#.utf8).write(to: store.fileURL)
        XCTAssertEqual(result(try send(initialize, context: task))?["instructions"] as? String, NiruxMCPServer.instructions + " " + KeepFactTool.instructions)
        let tools = try XCTUnwrap(result(try send(list, context: task))?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.map { $0["name"] as? String }, [HistorySearchTool.name, MemorySearchTool.name, FlagKnowledgeTool.name, CIStatusTool.name, KeepFactTool.name, SetupTool.name, ChangeSetupTool.name])
        func answer(_ name: String, _ arguments: [String: Any] = [:]) -> String? {
            let call: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
            return ((try? result(send(call, context: task)))?["content"] as? [[String: String]])?.first?["text"]
        }
        for name in [LeadTools.startTask] + LeadTools.spaceNames + PlanTools.taskNames {
            XCTAssertEqual(answer(name), NiruxMCPServer.teamOffAnswer(name))
        }
        XCTAssertEqual(answer(LeadTools.listTasks, ["space": "other"]), NiruxMCPServer.teamOffAnswer(LeadTools.listTasks))
        for name in TaskTools.followUpNames {
            XCTAssertNotEqual(answer(name), NiruxMCPServer.teamOffAnswer(name), "the app answers it")
        }
    }

    func testLongestKeptSquadRoleFitsWithSpaceTools() throws {
        var task = context
        task.environment["NIRUX_WORKSPACE_ID"] = "workspace"
        task.environment["NIRUX_LAUNCH_ID"] = "launch"
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space", stateDirectory: task.stateDirectory))
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"team":true,"tasksManageSpaces":true}"#.utf8).write(to: store.fileURL)
        let name = String(repeating: "A", count: SquadTools.maxNameLength)
        let role = String(repeating: "R", count: SquadTools.maxRoleLength)
        let shares = String(repeating: "S", count: LeadTools.maxTitleLength)
        let state = """
            {"workspaces":[{"id":"workspace","profileID":"space","isResident":true,"columns":[{"agentUUID":"column","claudeSessionID":"original"}]},
            {"id":"thread","profileID":"space","squad":{"shares":"\(shares)","members":[{"name":"\(name)","role":"\(role)",
            "kept":{"workspaceID":"workspace","spaceID":"space","conversation":{"cli":"claude","id":"original"}},"agentUUID":"column"}]}}]}
            """
        try Data(state.utf8).write(to: task.stateDirectory.appendingPathComponent("state.json"))
        let text = NiruxMCPServer.instructions(for: task)
        XCTAssertTrue(text.contains(NiruxMCPServer.taskSpaceInstructions))
        XCTAssertTrue(text.contains(ResidentTools.instructions))
        XCTAssertTrue(text.contains(SquadTools.instructions(name: name, role: role, shares: shares)))
        XCTAssertTrue(text.contains("Use say only for squad work"))
        XCTAssertTrue(text.contains("All members see even targeted replies"))
        XCTAssertTrue(text.contains("private chats, wakes, personal questions and unrelated replies"))
        let switched = state.replacingOccurrences(of: "claudeSessionID\":\"original", with: "claudeSessionID\":\"different")
        try Data(switched.utf8).write(to: task.stateDirectory.appendingPathComponent("state.json"))
        XCTAssertNil(task.listing.squadRole)
        XCTAssertLessThanOrEqual(text.count, 2048)
    }

    /// A task the user keeps as an agent lists wake_me and learns its role,
    /// its space's team on or off; any other task doesn't. Kept or let go
    /// while its agent runs, Claude Code is told to list the tools again.
    @MainActor
    func testAKeptTaskListsWakeMeTeamOnOrOff() throws {
        var task = context
        task.environment["NIRUX_WORKSPACE_ID"] = "workspace"
        task.environment["NIRUX_LAUNCH_ID"] = "launch"
        task.leadTimeout = 0.1
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space", stateDirectory: task.stateDirectory))
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let state = task.stateDirectory.appendingPathComponent("state.json")
        func keep(_ kept: Bool, asked: Bool = false) throws {
            let asker = asked ? #", {"id": "asker", "isResident": true, "asking": {"to": "workspace", "waitsForUser": false}}"# : ""
            try Data(#"{"workspaces": [{"id": "workspace", "profileID": "space"\#(kept ? #", "isResident": true"# : "")}\#(asker)]}"#.utf8)
                .write(to: state, options: .atomic)
        }
        let initialize: [String: Any] = ["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [:]]
        func instructions() throws -> String { try XCTUnwrap(result(try send(initialize, context: task))?["instructions"] as? String) }
        func names() throws -> [String] {
            try XCTUnwrap(result(try send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"], context: task))?["tools"] as? [[String: Any]])
                .compactMap { $0["name"] as? String }
        }
        func answer() -> String? {
            let call: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": ResidentTools.wakeMe, "arguments": [:]]]
            return ((try? result(send(call, context: task)))?["content"] as? [[String: String]])?.first?["text"]
        }
        for team in [true, false] {
            try Data(#"{"team": \#(team), "tasksManageSpaces": true, "dayPlan": true}"#.utf8).write(to: store.fileURL)
            try keep(false)
            XCTAssertFalse(try names().contains(ResidentTools.wakeMe))
            XCTAssertFalse(try instructions().contains(ResidentTools.instructions))
            try keep(true, asked: true)
            XCTAssertEqual(try names().filter(ResidentTools.names.contains), ResidentTools.names, "asked, team \(team)")
            try keep(true)
            XCTAssertEqual(try names().filter(ResidentTools.names.contains), [ResidentTools.wakeMe, ResidentTools.askAgent], "team \(team)")
            let text = try instructions()
            XCTAssertTrue(text.hasSuffix(ResidentTools.instructions), "team \(team)")
            XCTAssertLessThanOrEqual(text.count, 2048, "Claude Code cuts server instructions at 2,048 characters")
            XCTAssertNotEqual(answer(), NiruxMCPServer.teamOffAnswer(ResidentTools.wakeMe), "the app answers it")
        }
        XCTAssertEqual(NiruxMCPServer.toolNames.filter(ResidentTools.names.contains), ResidentTools.names, "pre-allowed, as the other tools")
        let call = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": ResidentTools.wakeMe, "arguments": [:]]
        ])
        XCTAssertTrue(NiruxMCPServer.isSlowCall(call, context: task), "the app takes it")
        let capabilities = result(try send(initialize, context: task))?["capabilities"] as? [String: [String: Bool]]
        XCTAssertEqual(capabilities?["tools"]?["listChanged"], true)

        let changes = OSAllocatedUnfairLock(initialState: [Bool]())
        let watches = NiruxMCPServer.watchListing(task) { listing in changes.withLock { $0.append(listing.isResident) } }
        defer { watches.forEach { $0.cancel() } }
        // Saved again, the same: nothing to list again. A save may stir
        // the folder more than once: each change is told once.
        try keep(true)
        try keep(false)
        waitUntil("let go") { changes.withLock { $0.last } == false }
        try keep(false)
        try keep(true)
        waitUntil("kept again") { changes.withLock { $0.last } == true }
        XCTAssertEqual(changes.withLock { $0 }, [false, true])
        // Asked a question, then not anymore: answer_agent comes and goes.
        let asked = OSAllocatedUnfairLock(initialState: [Bool]())
        let listings = NiruxMCPServer.watchListing(task) { listing in asked.withLock { $0.append(listing.isAsked) } }
        defer { listings.forEach { $0.cancel() } }
        try keep(true, asked: true)
        waitUntil("asked") { asked.withLock { $0.last } == true }
        try keep(true)
        waitUntil("answered") { asked.withLock { $0.last } == false }
    }

    /// The state folder stirs with every save, backup and Mission file:
    /// the residence is read again only once state.json itself changed.
    func testTheResidenceIsReadAgainOnlyOnceStateJSONChanged() throws {
        let folder = try temporaryFolder("nirux-residence")
        let state = folder.appendingPathComponent("state.json")
        try Data(#"{"workspaces": []}"#.utf8).write(to: state, options: .atomic)
        var reading = ListingReading(files: [state], listing: false)
        var reads = 0
        func reread(_ resident: Bool) -> Bool? {
            reading.reread {
                reads += 1
                return resident
            }
        }
        try Data("[]".utf8).write(to: folder.appendingPathComponent("missions.json"), options: .atomic)
        XCTAssertNil(reread(true))
        XCTAssertEqual(reads, 0, "another file")
        try Data(#"{"workspaces": [ ]}"#.utf8).write(to: state, options: .atomic)
        XCTAssertEqual(reread(true), true)
        XCTAssertNil(reread(true))
        XCTAssertEqual(reads, 1)
    }

    func testHandshakeListsTheReadOnlyTools() throws {
        // Claude probes a newer protocol first and falls back on this error.
        let probe = try send(["jsonrpc": "2.0", "id": "probe", "method": "server/discover"])
        XCTAssertEqual(error(probe), -32601)
        XCTAssertEqual(probe?["id"] as? String, "probe")

        let initialize = result(try send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]]))
        XCTAssertEqual(initialize?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((initialize?["serverInfo"] as? [String: Any])?["name"] as? String, "nirux")
        XCTAssertTrue((initialize?["instructions"] as? String)?.contains("history_search reads") == true)
        let future = result(try send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2099-01-01"]]))
        XCTAssertEqual(future?["protocolVersion"] as? String, NiruxMCPServer.protocolVersions[0])

        XCTAssertNil(try send(["jsonrpc": "2.0", "method": "notifications/initialized"]))
        XCTAssertEqual(result(try send(["jsonrpc": "2.0", "id": 2, "method": "ping"]))?.count, 0)

        let tools = try XCTUnwrap(result(try send(["jsonrpc": "2.0", "id": 3, "method": "tools/list"]))?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["history_search", "memory_search", "ci_status"])
        XCTAssertEqual((tools[2]["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        XCTAssertEqual((tools[0]["inputSchema"] as? [String: Any])?["required"] as? [String], ["query"])
        XCTAssertEqual((tools[0]["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        let memory = try XCTUnwrap(tools.first { $0["name"] as? String == "memory_search" })
        let schema = try XCTUnwrap(memory["inputSchema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual(properties["query"]?["type"] as? String, "string")
        XCTAssertEqual(properties["scope"]?["enum"] as? [String], ["all", "always", "team", "when_relevant"])
        XCTAssertEqual(properties["scope"]?["default"] as? String, "all")
        XCTAssertEqual(properties["limit"]?["minimum"] as? Int, 1)
        XCTAssertEqual(properties["limit"]?["maximum"] as? Int, 20)
        XCTAssertEqual(properties["limit"]?["default"] as? Int, 8)
        let hints = try XCTUnwrap(memory["annotations"] as? [String: Bool])
        XCTAssertEqual(hints["readOnlyHint"], true)
        XCTAssertEqual(hints["destructiveHint"], false)
        XCTAssertEqual(hints["openWorldHint"], false)
        XCTAssertTrue((initialize?["instructions"] as? String)?.contains("memory_search") == true)
    }

    func testMemorySearchCallWithoutArgumentsReadsTheActiveSpace() throws {
        var context = self.context
        context.environment["CLAUDE_CONFIG_DIR"] = folder + "/claude"
        let url = try XCTUnwrap(SpaceBrief.briefURL(spaceID: "space", stateDirectory: context.stateDirectory))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("- Run the tests.".utf8).write(to: url)
        let reply = result(try send([
            "jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "memory_search"]
        ], context: context))
        XCTAssertEqual(reply?["isError"] as? Bool, false)
        let content = try XCTUnwrap(reply?["content"] as? [[String: String]])
        XCTAssertEqual(content.first?["text"], "[Always · brief.md:1] Run the tests.")
    }

    func testMemorySearchAccountsForEscapesOnTheWire() throws {
        var context = self.context
        context.environment["CLAUDE_CONFIG_DIR"] = folder + "/claude"
        let repo = URL(fileURLWithPath: context.workingDirectory)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let quotes = String(repeating: "\"", count: 500)
        let rules = (1...20).map { "- Rule \($0) \(quotes)" }.joined(separator: "\n")
        try Data(rules.utf8).write(to: repo.appendingPathComponent("CLAUDE.md"))
        let call = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"memory_search","arguments":{"limit":20}}}"#.utf8)
        let reply = try XCTUnwrap(NiruxMCPServer.reply(to: call, context: context))
        XCTAssertLessThanOrEqual(reply.count, 16_000)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        let content = try XCTUnwrap(result(object)?["content"] as? [[String: String]])
        let answer = try XCTUnwrap(content.first?["text"])
        XCTAssertTrue(answer.contains("[Team · CLAUDE.md:1]"))
        XCTAssertTrue(answer.contains("Results truncated"))
    }

    func testBrokenMessagesGetErrorsAndResponsesNone() throws {
        let garbage = try XCTUnwrap(NiruxMCPServer.reply(to: Data("{oops".utf8), context: context))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: garbage) as? [String: Any])
        XCTAssertEqual(error(parsed), -32700)
        XCTAssertTrue(parsed["id"] is NSNull)
        XCTAssertEqual(error(try send([["jsonrpc": "2.0", "id": 1, "method": "ping"]])), -32600)
        XCTAssertNil(try send(["jsonrpc": "2.0", "id": 4, "result": [:]]), "a response to the server")
        XCTAssertNil(try send(["jsonrpc": "2.0", "id": true, "method": "ping"]), "a boolean is no id")
        // Read as infinity, which can't be written back: no answer, no crash.
        XCTAssertNil(NiruxMCPServer.reply(to: Data(#"{"jsonrpc":"2.0","id":-1e400,"method":"ping"}"#.utf8), context: context))
        XCTAssertEqual(error(try send(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "rm"]])), -32602)
        XCTAssertEqual(error(try send([
            "jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "history_search", "arguments": "B3b"]
        ])), -32602)
    }

    // MARK: - history_search

    private func call(_ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let reply = result(try send(["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": [
            "name": "history_search", "arguments": arguments
        ]]))
        let content = try XCTUnwrap(reply?["content"] as? [[String: Any]])
        return (try XCTUnwrap(content.first?["text"] as? String), try XCTUnwrap(reply?["isError"] as? Bool))
    }

    func testSearchAnswersAndEachCallIsCounted() throws {
        try FileManager.default.createDirectory(atPath: folder + "/repo", withIntermediateDirectories: true)
        try HistorySearchTests.git(["init", "-q"], at: folder + "/repo")
        let transcript = folder + "/projects/" + HistorySearch.claudeFolderName(folder + "/repo") + "/past.jsonl"
        try FileManager.default.createDirectory(
            atPath: (transcript as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try [
            try HistorySearchTests.prompt("Freeze Telegram for now.", at: "2026-10-01T08:00:00Z", cwd: folder + "/repo"),
            try HistorySearchTests.answer("Telegram is frozen.", at: "2026-10-01T08:01:00Z")
        ].joined(separator: "\n").write(toFile: transcript, atomically: true, encoding: .utf8)

        let found = try call(["query": "telegram frozen", "limit": 5])
        XCTAssertFalse(found.isError)
        XCTAssertTrue(
            found.text.contains("[1] 2026-10-01 08:01 +00:00 · Claude · branch main · in repo · session past\n> Telegram is frozen."),
            found.text
        )
        XCTAssertTrue(try call(["query": "telegram", "before": "2026-10-01T08:00:30Z"]).text.contains("1 found in 1 conversation"))

        for (arguments, reason) in [
            (["limit": 3], "query must be a string"),
            (["query": "x", "limit": "3"], "limit must be a whole number"),
            (["query": "x", "limit": 2.5], "limit must be a whole number"),
            (["query": "x", "before": "last week"], "before must be an ISO 8601 date"),
            (["query": " "], "The query is empty")
        ] as [([String: Any], String)] {
            let answer = try call(arguments)
            XCTAssertTrue(answer.isError, reason)
            XCTAssertTrue(answer.text.hasPrefix(reason), answer.text)
        }

        let log = try XCTUnwrap(HistorySearchUsage.fileURL(spaceID: "space", stateDirectory: context.stateDirectory))
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2, "only searches are counted")
        let first = try JSONDecoder().decode(HistorySearchUsage.Entry.self, from: Data(lines[0].utf8))
        XCTAssertEqual(first.session, "current")
        XCTAssertEqual(first.agent, "column")
        XCTAssertEqual(first.query, "telegram frozen")
        XCTAssertEqual([first.limit, first.found, first.shown, first.searched], [5, 1, 1, 1])
        let second = try JSONDecoder().decode(HistorySearchUsage.Entry.self, from: Data(lines[1].utf8))
        XCTAssertEqual(second.before, "2026-10-01T08:00:30.000Z")
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode, 0o600)

        // Outside Nirux there is no space to count in.
        var outside = context
        outside.environment = [:]
        XCTAssertNotNil(try send(["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": [
            "name": "history_search", "arguments": ["query": "telegram"]
        ]], context: outside))
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count, 2)
    }

    func testTheUsageLogStaysBoundedAndFollowsNoLink() throws {
        let state = URL(fileURLWithPath: folder + "/state")
        let log = try XCTUnwrap(HistorySearchUsage.fileURL(spaceID: "space", stateDirectory: state))
        let entry = HistorySearchUsage.Entry(
            at: 0, query: String(repeating: "q", count: 1_000), limit: 8, found: 0, shown: 0, searched: 0, isCut: false,
            milliseconds: 1
        )
        for _ in 0..<(HistorySearchUsage.maxFileBytes / 1_000 + 10) {
            HistorySearchUsage.append(entry, spaceID: "space", stateDirectory: state)
        }
        let previous = log.deletingLastPathComponent().appendingPathComponent(HistorySearchUsage.previousFileName)
        XCTAssertLessThanOrEqual(try Data(contentsOf: log).count, HistorySearchUsage.maxFileBytes)
        XCTAssertGreaterThan(try Data(contentsOf: previous).count, HistorySearchUsage.maxFileBytes - 2_000)

        let target = folder + "/elsewhere.txt"
        try "kept\n".write(toFile: target, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: log)
        try FileManager.default.createSymbolicLink(atPath: log.path, withDestinationPath: target)
        HistorySearchUsage.append(entry, spaceID: "space", stateDirectory: state)
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "kept\n")
    }

    // MARK: - Launch

    @MainActor
    func testCodexLaunchCarriesNiruxMCPAndColumnContext() throws {
        let executable = "/Applications/It's Nirux.app/Contents/MacOS/Nirux"
        let command = NiruxShellView.codexCommand(mode: .default, niruxExecutable: executable, handoverPrompt: "Go")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s\n' " + command.dropFirst("command codex ".count)]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let words = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        process.waitUntilExit()
        XCTAssertEqual(Array(words.suffix(3)), NiruxMCPServer.codexArguments(executable: executable) + ["Go"])
        let config = try XCTUnwrap(words.dropLast().last)
        XCTAssertTrue(config.contains("mcp_servers.nirux={command=\"\(executable)\""))
        XCTAssertTrue(config.contains(#"args=["--hook","claude","--mcp"]"#))
        XCTAssertTrue(config.hasSuffix(",tool_timeout_sec=\(NiruxMCPServer.codexToolTimeout)}"), "Codex's own 60 s would cut a ci_status wait")
        for key in ["NIRUX_WORKSPACE_ID", "NIRUX_AGENT_UUID", "NIRUX_PROFILE_ID", "NIRUX_STATE_DIR", "NIRUX_LAUNCH_ID", "NIRUX_LEAD"] {
            XCTAssertTrue(config.contains("\"\(key)\""), key)
        }
    }

    /// The arguments survive the shell as one word each, the config parses,
    /// and the handover prompt stays a prompt.
    @MainActor
    func testClaudeLaunchLineStartsTheServer() throws {
        let executable = "/Applications/It's Nirux.app/Contents/MacOS/Nirux"
        let command = NiruxShellView.claudeCommand(mode: .default, niruxExecutable: executable, handoverPrompt: "Go")
        XCTAssertTrue(command.hasPrefix("command claude '--mcp-config="), command)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s\\n' " + command.dropFirst("command claude ".count)]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let words = try XCTUnwrap(String(bytes: data, encoding: .utf8)).split(separator: "\n").map(String.init)
        XCTAssertEqual(words.count, 3, words.joined(separator: "\n"))
        XCTAssertEqual(words.last, "Go")
        XCTAssertEqual(words[1], "--allowedTools=" + NiruxMCPServer.toolNames.map { "mcp__nirux__\($0)" }.joined(separator: ","))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(words[0].dropFirst("--mcp-config=".count).utf8)) as? [String: Any])
        let server = try XCTUnwrap((config["mcpServers"] as? [String: Any])?["nirux"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, executable)
        XCTAssertEqual(server["args"] as? [String], ["--hook", "claude", "--mcp"])

        XCTAssertEqual(NiruxShellView.claudeCommand(mode: .default), "command claude")
    }
}
