import Foundation
import os

/// `Nirux --hook claude --mcp`: the Model Context Protocol server Nirux
/// gives the Claude agents it launches (`claudeArguments`), over stdin and
/// stdout, one JSON-RPC message per line. Its searches read local project files.
/// Spelled as a hook, like the status line, so that an older build at
/// the same path (a rollback) takes the messages for a hook payload instead
/// of launching its UI: it waits for the end of stdin, records nothing, and
/// Claude reports the server as failed. See "Agent history search" in
/// docs/design/projects.md.
enum NiruxMCPServer {
    static let serverName = "nirux"
    /// Newest first: a client asking for another gets the first.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let maxLineBytes = 1_000_000
    /// What Claude adds to the system prompt for this server.
    static let instructions = """
        history_search reads this project's past Claude conversations: use it when a task builds on earlier \
        work or a past decision comes up. memory_search finds project rules and notes. \
        Nirux's binary ($NIRUX_CLI_PATH) starts no task: run it only for the --mission commands Nirux \
        gives you, and never launch the app itself (open -a Nirux, open -n): that can open a second one.
        """

    /// For the agent of a Nirux workspace that isn't a space's Lead: its
    /// tools (TaskTools).
    static let taskInstructions = """
        start_task delegates to a sub-task. Use list_tasks, tell, reply and ask_user to follow up. Sub-tasks cannot delegate. \
        [Nirux Mission] messages bring questions and results. End your turn while waiting, report once dependencies finish. \
        For --mission ask include --kind (decision, access or spec-mismatch) and --recommend (your choice or needed access). \
        To merge your pull request, queue_pull_request, \
        not gh, unless there is no queue. Merge the base branch into yours only when it conflicts, the queue left it out \
        of a red train, or you build on what just landed. For CI, use ci_status, not gh. \
        Never wait awake: call it with wait and end your turn.
        """

    /// Added for a task whose space lets its tasks manage spaces.
    static let taskSpaceInstructions = """
        Manage spaces and read other spaces' tasks only when the user asks. Deleting your space moves you too.
        """

    /// For an agent outside a Nirux workspace, which has no task tools.
    static let skillInstructions = """
        To start a task, or a sub-task of yours, in its own worktree, use the nirux-worktree skill.
        """

    /// The Lead's role (docs/design/spaces.md, "The Lead"), for the Claude of a
    /// space's Lead workspace: what it may do, and what it hands to the
    /// user.
    static let leadInstructions = """
        You are the Lead of this Nirux space. Read list_tasks first. Start tasks only with start_task. For product work, \
        read_product and pass product to every start_task, even the first. Reuse its task for fixes. \
        Omit it for questions and independent technical operations. Group related fixes. Follow up and review \
        with tell, the user's tasks too. This checkout is the user's, work goes to tasks: don't edit, commit or switch \
        branches in it. Tasks' \
        questions and results arrive as [Nirux Mission] messages, typed or brought in by Nirux's hook: \
        end your turn after starting or telling tasks. Never poll, sleep or wait awake: for CI, call ci_status with wait, not gh, \
        then end your turn; for a train, queue_merge's line comes. Use reply when the brief, code or conversation \
        answers a question; otherwise ask_user and explain why: settle what you can, never what is the user's. \
        The user follows the sidebar: when a task's next step or blocker changes, record it with \
        set_task_context, and close merged or abandoned tasks with close_task: Nirux cleans up worktree and branch. \
        Merge only via queue_merge, with cadence train: one CI run per batch, so never tell a task to merge the base branch \
        unless its pull request conflicts, the queue left it out of a red train, or it builds on what just landed. Use standard \
        where the repository can't take a train. Record each review with record_review; when two tasks get the same kind of \
        finding, propose_rule: the user decides. Create, edit or delete spaces, or move tasks between them, only when the user asks; \
        otherwise stay in this space.
        """

    /// The instructions for whoever launched the server: the Lead's role
    /// comes first in its workspace (`NIRUX_LEAD=1`); any other agent
    /// learns how to start a task, with its tools in a Nirux workspace. A
    /// task's agent in a space without its team learns neither, as in its
    /// terminal.
    static func instructions(for context: Context) -> String {
        if context.isLead { return leadInstructions + "\n\n" + instructions + " " + KeepFactTool.instructions }
        guard context.isWorkspaceAgent else { return instructions + "\n\n" + skillInstructions }
        let instructions = instructions + " " + KeepFactTool.instructions
        // A kept task's role, a squad member's: team on or off.
        let listing = context.listing
        let role = (listing.isResident ? "\n\n" + ResidentTools.instructions : "") + (listing.squadRole.map { "\n\n" + $0 } ?? "")
        guard context.hasTeam else { return instructions + role }
        return instructions + "\n\n" + taskInstructions + (context.tasksManageSpaces ? "\n\n" + taskSpaceInstructions : "") + role
    }

    static let serverArguments = ["--hook", "claude", "--mcp"]

    static func localServer(in config: [String: Any]) -> [String: Any]? {
        guard let servers = config["mcpServers"] as? [String: Any], let server = servers[serverName] as? [String: Any],
              let command = server["command"] as? String, (command as NSString).lastPathComponent == "Nirux",
              server["args"] as? [String] == serverArguments else { return nil }
        return server
    }

    /// `--mcp-config=<this server>` and `--allowedTools=<its tools>` for
    /// `claude`, unquoted. The config goes inline, not in a file: Claude
    /// refuses to start when a config file is missing, and a column
    /// replays its launch line on restart. The `=` forms keep the variadic
    /// options from taking the next argument (a handover prompt). The
    /// tools don't ask: history_search only reads the project, and the
    /// Lead's act through the app, which refuses what it may not do and asks
    /// the user before deleting a space.
    static func claudeArguments(executable: String) -> [String] {
        let server: [String: Any] = ["type": "stdio", "command": executable, "args": serverArguments]
        let config = json(["mcpServers": [serverName: server]]).flatMap { String(bytes: $0, encoding: .utf8) } ?? "{}"
        let allowed = toolNames.map { "mcp__\(serverName)__\($0)" }.joined(separator: ",")
        return ["--mcp-config=" + config, "--allowedTools=" + allowed]
    }

    private static let codexServerKey = "mcp_servers.\(serverName)"

    static func hasCodexLaunchOverride(in arguments: [String]) -> Bool {
        zip(arguments, arguments.dropFirst()).contains { flag, value in
            (flag == "-c" || flag == "--config") && value.hasPrefix(codexServerKey + "={")
                && value.contains(#"args=["--hook","claude","--mcp"]"#)
        }
    }

    /// Seconds Codex gives each call to this server: its own default, 60 s,
    /// would cut start_task (up to 315 s) and ci_status
    /// (`CIStatusTool.callTime`).
    static let codexToolTimeout = 900

    static let terminalIdentity = [
        "NIRUX_WORKSPACE_ID", "NIRUX_AGENT_UUID", "NIRUX_PROFILE_ID", "NIRUX_STATE_DIR",
        LeadChannel.environmentKey, NiruxLaunchAuthorization.environmentKey
    ]

    /// Codex forwards only named environment variables to stdio servers.
    static func codexArguments(executable: String) -> [String] {
        let context = terminalIdentity + ["CLAUDE_CONFIG_DIR"]
        let variables = context.map(SpaceBrief.tomlBasicString).joined(separator: ",")
        let config = "\(codexServerKey)={command=\(SpaceBrief.tomlBasicString(executable)),"
            + #"args=["--hook","claude","--mcp"],env_vars=["# + variables + "],tool_timeout_sec=\(codexToolTimeout)}"
        return ["-c", config]
    }

    private static let searchToolNames = [HistorySearchTool.name, MemorySearchTool.name]
    /// Answered by the server itself, for an agent Nirux started.
    private static let localToolNames = searchToolNames + [FlagKnowledgeTool.name, CIStatusTool.name]

    /// The app's, for every agent Nirux started, its space's team on or off.
    private static let sharedToolNames = [KeepFactTool.name, SetupTool.name, ChangeSetupTool.name]
    private static var sharedToolDefinitions: [[String: Any]] {
        [KeepFactTool.definition, SetupTool.definition, ChangeSetupTool.definition]
    }

    /// Every tool, pre-allowed for every Claude Nirux launches; the Lead's
    /// are listed to a Lead only, a task's (the same names) to the agent of
    /// any other Nirux workspace, and the app checks each call.
    static let toolNames: [String] = [
        localToolNames, sharedToolNames, LeadTools.names, [TaskTools.queuePullRequest], PlanTools.names, ProductTools.names, ResidentTools.names,
        SquadTools.names,
    ].flatMap { $0 }

    /// Who runs the server, and where.
    struct Context: Sendable {
        var workingDirectory: String
        var environment: [String: String]
        var stateDirectory: URL
        /// `~/.claude/projects`, or under `CLAUDE_CONFIG_DIR`.
        var claudeProjects: URL
        var timeZone = TimeZone.current
        var gitPath = "/usr/bin/git"

        /// The space (`NIRUX_PROFILE_ID`) of the column that launched the
        /// agent; nil outside Nirux.
        var spaceID: String? { nonEmpty("NIRUX_PROFILE_ID") }
        /// Claude's session: the one that started the server. Claude sets
        /// it once, so after `/clear` or `/resume` it names the previous one.
        var sessionID: String? { nonEmpty("CLAUDE_CODE_SESSION_ID") }
        /// Launched in a space's Lead workspace (see `WorkspaceState.isLead`).
        var isLead: Bool { environment[LeadChannel.environmentKey] == "1" }
        /// Launched by a Nirux workspace's terminal, which names itself (the
        /// app can tell who calls) and carries this launch's id: one opened
        /// by a link from outside Nirux has none, and its agents get no task
        /// tools (the app refuses them too).
        var isWorkspaceAgent: Bool {
            nonEmpty("NIRUX_WORKSPACE_ID") != nil && nonEmpty("NIRUX_AGENT_UUID") != nil
                && nonEmpty(NiruxLaunchAuthorization.environmentKey) != nil
        }
        /// The space its workspace is in (`Persistence.spaceID`).
        var workspaceSpaceID: String? { Persistence.spaceID(environment: environment, stateDirectory: stateDirectory) }

        /// What changes its tools while it runs, at the last save.
        struct Listing: Equatable, Sendable {
            /// A task kept as an agent: it lists wake_me and ask_agent, its team on or off.
            var isResident = false
            /// Another agent's question to it is open: it lists answer_agent.
            var isAsked = false
            /// What a squad's member is told of itself (`SquadTools.instructions`): it lists say.
            var squadRole: String?
            /// Its space's Product holds a task, for a Lead, or one its session works for: it lists the product tools.
            var worksOnProduct = false
        }

        var listing: Listing {
            guard isLead || isWorkspaceAgent, let workspaceID = nonEmpty("NIRUX_WORKSPACE_ID") else { return Listing() }
            let register = product.flatMap { try? $0.load() }
            let tasks = isLead ? register?.items : register?.tasks(ofSession: workspaceID)
            var listing = Listing(worksOnProduct: tasks?.isEmpty == false)
            if !isLead, let saved = Persistence.savedWorkspace(workspaceID, stateDirectory: stateDirectory) {
                (listing.isResident, listing.isAsked) = (saved.isResident, saved.isResident && saved.isAsked)
                listing.squadRole = nonEmpty("NIRUX_AGENT_UUID").flatMap { saved.squadRoles[$0] }
            }
            return listing
        }

        /// What `listing` is read from.
        var listingFiles: [URL] {
            guard isLead || isWorkspaceAgent else { return [] }
            return [stateDirectory.appendingPathComponent("state.json")] + (product.map { [$0.fileURL] } ?? [])
        }

        /// Its space's `product.json`.
        private var product: ProductRegister.Store? {
            workspaceSpaceID.flatMap { ProductRegister.Store(spaceID: $0, stateDirectory: stateDirectory) }
        }

        var isResident: Bool { listing.isResident }

        /// A task's agent whose space lets its tasks manage spaces, for the
        /// tools it lists and learns about.
        var tasksManageSpaces: Bool {
            guard !isLead, isWorkspaceAgent, let space = workspaceSpaceID else { return false }
            return SpaceDefaultsStore.defaults(forSpace: space, stateDirectory: stateDirectory).tasksCanManageSpaces(inSpace: space)
        }

        /// Its space's "Lead and team" switch (`SpaceDefaults.hasTeam`); on
        /// outside a space.
        var hasTeam: Bool {
            guard let space = workspaceSpaceID else { return true }
            return SpaceDefaultsStore.defaults(forSpace: space, stateDirectory: stateDirectory).hasTeam
        }

        /// Its space's day plan is on: the plan's tools are listed.
        var plansTheDay: Bool {
            guard isLead || isWorkspaceAgent, let space = workspaceSpaceID else { return false }
            return SpaceDefaultsStore.defaults(forSpace: space, stateDirectory: stateDirectory).plansTheDay
        }

        /// The tools the app answers for this agent: the Lead's, or a task's.
        /// The app refuses a task's space tools unless the space the task
        /// is in when it calls lets its tasks manage spaces, and the plan's
        /// while the space's day plan is off; this server refuses those
        /// that start new work while its space's team is off.
        var appToolNames: [String] {
            if isLead { return sharedToolNames + LeadTools.names + PlanTools.leadNames + ProductTools.names + SquadTools.creationNames }
            guard isWorkspaceAgent else { return [] }
            return [
                sharedToolNames, TaskTools.callableNames, PlanTools.taskNames, ProductTools.taskNames, ResidentTools.names, SquadTools.names,
            ].flatMap { $0 }
        }

        /// Their definitions, for `tools/list`.
        var appToolDefinitions: [[String: Any]] {
            let listing = listing
            if isLead {
                return sharedToolDefinitions + LeadTools.definitions + (plansTheDay ? PlanTools.leadDefinitions : [])
                    + ProductTools.leadDefinitions + [SquadTools.createDefinition, SquadTools.listDefinition]
            }
            guard isWorkspaceAgent else { return [] }
            // None needs the team.
            let own = (listing.worksOnProduct ? ProductTools.taskDefinitions : [])
                + (listing.isResident ? ResidentTools.definitions(answering: listing.isAsked) : [])
                // A client may keep its initial tool list for the entire conversation.
                + (listing.isResident || listing.squadRole != nil ? [SquadTools.sayDefinition] : [])
            guard hasTeam else { return sharedToolDefinitions + own }
            return sharedToolDefinitions + TaskTools.definitions(managingSpaces: tasksManageSpaces) + (plansTheDay ? PlanTools.taskDefinitions : []) + own
                + (listing.squadRole == nil ? [SquadTools.createDefinition, SquadTools.listDefinition] : [])
        }
        /// Tests shorten the Lead's calls' wait for the app.
        var leadTimeout: TimeInterval?

        func nonEmpty(_ key: String) -> String? {
            environment[key].flatMap { $0.isEmpty ? nil : $0 }
        }

        static func current() -> Context {
            let environment = ProcessInfo.processInfo.environment
            let configDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
            return Context(
                workingDirectory: FileManager.default.currentDirectoryPath,
                environment: environment,
                stateDirectory: Persistence.stateDirectory,
                claudeProjects: configDirectory.appendingPathComponent("projects")
            )
        }
    }

    struct ToolResult: Equatable {
        let text: String
        let isError: Bool
    }

    /// Answers each line of stdin until it closes, or Claude stops
    /// reading: a closed pipe ends the server rather than killing it.
    static func run(context: Context = .current()) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let output = ServerOutput()
        // Claude Code lists them again at its next turn.
        let watches = watchListing(context) { _ in output.write(toolsChanged) }
        defer { watches.forEach { $0.cancel() } }
        // An app tool's call can wait minutes for the app, ci_status for
        // GitHub: each answers on its own, so pings and other calls are read
        // and answered meanwhile.
        let slowCalls = DispatchQueue(label: "nirux.mcp.lead-calls", attributes: .concurrent)
        while let line = readLine(strippingNewline: true), !output.isClosed {
            let data = Data(line.utf8)
            if isSlowCall(data, context: context) {
                slowCalls.async { output.write(reply(to: data, context: context)) }
            } else {
                output.write(reply(to: data, context: context))
            }
        }
        return 0
    }

    /// A `tools/call` of one of the tools the app answers for this agent,
    /// or of ci_status.
    static func isSlowCall(_ line: Data, context: Context) -> Bool {
        guard line.count <= maxLineBytes,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["method"] as? String == "tools/call",
              let name = (object["params"] as? [String: Any])?["name"] as? String
        else { return false }
        return name == CIStatusTool.name || context.appToolNames.contains(name)
    }

    /// The answer to one message, without its newline; nil for a
    /// notification, or a response.
    static func reply(to line: Data, context: Context) -> Data? {
        guard line.count <= maxLineBytes, let message = try? JSONSerialization.jsonObject(with: line) else {
            return response(id: NSNull(), error: (-32700, "Parse error"))
        }
        // Batches went away in 2025-06-18; no client sends them.
        guard let object = message as? [String: Any] else {
            return response(id: NSNull(), error: (-32600, "Invalid request"))
        }
        guard let method = object["method"] as? String, let id = object["id"], isRequestID(id) else { return nil }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String
            let version = asked.flatMap { protocolVersions.contains($0) ? $0 : nil } ?? protocolVersions[0]
            return response(id: id, result: [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": [
                    "name": serverName, "title": "Nirux",
                    "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
                ],
                "instructions": instructions(for: context)
            ])
        case "ping":
            return response(id: id, result: [:])
        case "tools/list":
            let flag = context.isLead || context.isWorkspaceAgent ? [FlagKnowledgeTool.definition] : []
            let local = [HistorySearchTool.definition, MemorySearchTool.definition] + flag + [CIStatusTool.definition]
            return response(id: id, result: ["tools": local + context.appToolDefinitions])
        case "tools/call":
            let name = params["name"] as? String
            guard let name, localToolNames.contains(name) || context.appToolNames.contains(name) else {
                return response(id: id, error: (-32602, "Unknown tool: \(name ?? "none")"))
            }
            guard let arguments = params["arguments"] as? [String: Any] ?? (params["arguments"] == nil ? [:] : nil) else {
                return response(id: id, error: (-32602, "The arguments must be an object."))
            }
            let result = switch name {
            case HistorySearchTool.name: HistorySearchTool.call(arguments, context: context)
            case MemorySearchTool.name: MemorySearchTool.call(arguments, context: context)
            case FlagKnowledgeTool.name: FlagKnowledgeTool.call(arguments, context: context)
            case CIStatusTool.name: CIStatusTool.call(arguments, context: context)
            default: callAppTool(name, arguments: arguments, context: context, callerThreadID: callerThread(of: name, in: params["_meta"]))
            }
            return response(id: id, result: [
                "content": [["type": "text", "text": result.text]],
                "isError": result.isError
            ])
        default:
            return response(id: id, error: (-32601, "Method not found: \(method)"))
        }
    }

    /// Codex's thread, or the Antigravity conversation the user sees: a
    /// subagent's call (its own `conversation_id`) belongs to that one.
    private static func callerThread(of tool: String, in meta: Any?) -> String? {
        let meta = meta as? [String: Any]
        if tool == SquadTools.say {
            let id = meta?["antigravity.google/root_conversation_id"] ?? meta?["antigravity.google/conversation_id"] ?? meta?["threadId"]
            return id.map { $0 as? String ?? "" }
        }
        return (meta?["threadId"] ?? (ResidentTools.names.contains(tool) ? meta?["antigravity.google/root_conversation_id"] : nil)) as? String
    }

    /// A Lead's or a task's tool: checked here, then sent to the running
    /// app, which acts and answers (see LeadChannel).
    static func callAppTool(_ name: String, arguments: [String: Any], context: Context, callerThreadID: String? = nil) -> ToolResult {
        // An agent started while the team was on still lists them.
        let needsNoTeam = sharedToolNames + [SquadTools.say] + ResidentTools.names + ProductTools.taskNames
        if !context.isLead, !needsNoTeam.contains(name), !context.hasTeam,
           !TaskTools.followUpNames.contains(name) || LeadTools.isSpaceCall(name, arguments) {
            return ToolResult(text: teamOffAnswer(name), isError: true)
        }
        if let problem = LeadTools.problem(tool: name, arguments: arguments, subtask: !context.isLead) {
            return ToolResult(text: problem, isError: true)
        }
        switch send(name, arguments, context: context, callerThreadID: ([KeepFactTool.name, SquadTools.say] + ResidentTools.names).contains(name) ? callerThreadID : nil) {
        case nil:
            return ToolResult(text: "This terminal isn't one of Nirux's.", isError: true)
        case .answered(let response):
            return ToolResult(text: response.text, isError: response.isError)
        case .notTaken:
            let take = context.leadTimeout ?? LeadTools.takeTimeout
            return ToolResult(
                text: "Nirux didn't take the call within \(Int(take)) seconds: it may be closed or busy. Nothing was done: "
                    + "try again later, or tell the user.",
                isError: true
            )
        case .stillWorking where name == LeadTools.dailyPass:
            return ToolResult(text: "Nirux is still reading GitHub: call daily_pass again in a minute, it reads the same window.", isError: true)
        case .stillWorking where name == ChangeSetupTool.name:
            return ToolResult(text: "Nirux is still at it: read_setup says in a moment what is set.", isError: true)
        case .stillWorking:
            return ToolResult(
                text: "Nirux took the call but hasn't finished: it may still be doing it. Don't call again; "
                    + "list_tasks shows the result in a moment.",
                isError: true
            )
        }
    }

    /// Hands a call to the running app; nil in a terminal that isn't one of
    /// Nirux's.
    static func send(
        _ tool: String, _ arguments: [String: Any], context: Context, callerThreadID: String? = nil
    ) -> LeadChannel.Outcome? {
        guard let workspaceID = context.nonEmpty("NIRUX_WORKSPACE_ID"), let agentUUID = context.nonEmpty("NIRUX_AGENT_UUID"),
              let data = try? JSONSerialization.data(withJSONObject: arguments), let json = String(data: data, encoding: .utf8)
        else { return nil }
        let request = LeadChannel.Request(
            id: UUID().uuidString, tool: tool, arguments: json,
            workspaceID: workspaceID, agentUUID: agentUUID, createdAt: Date().timeIntervalSince1970,
            callerThreadID: callerThreadID,
            callerProcess: tool == SquadTools.say && callerThreadID == nil ? ProcessInstance.firstNonShellAncestor(from: getppid()) : nil,
            spaceID: context.workspaceSpaceID
        )
        return LeadChannel.send(
            request, stateDirectory: context.stateDirectory, takeTimeout: context.leadTimeout ?? LeadTools.takeTimeout,
            workTimeout: context.leadTimeout ?? LeadTools.workTimeout(for: tool)
        )
    }

    /// Calls `changed` with what changes `context`'s tools each time it
    /// does while its agent runs: the user keeps its task as an agent or
    /// lets it go (wake_me and ask_agent come or go), another agent's
    /// question to it opens or ends (answer_agent), its session is linked to
    /// a product task. A folder's entries change as its file is saved;
    /// nothing runs in between.
    static func watchListing(_ context: Context, changed: @escaping @Sendable (Context.Listing) -> Void) -> [DispatchSourceFileSystemObject] {
        let reading = OSAllocatedUnfairLock(initialState: ListingReading(files: context.listingFiles, listing: context.listing))
        let queue = DispatchQueue(label: "nirux.mcp.listing")
        return context.listingFiles.map { $0.deletingLastPathComponent() }.compactMap { folder in
            // A space has no folder before its first save.
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: queue)
            source.setEventHandler {
                if let listing = reading.withLock({ $0.reread { context.listing } }) { changed(listing) }
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            return source
        }
    }

    static let toolsChanged = Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8)

    static func teamOffAnswer(_ tool: String) -> String {
        "\(tool) is off because this space’s Lead and team are off. Nothing was done: do the work yourself, or tell the "
            + "user, who can turn them on in Space Settings › Lead."
    }

    /// A string or a finite number: not a boolean, which JSONSerialization
    /// also reads as an NSNumber, nor null, nor `1e400`, which it reads as
    /// infinity and can't write back.
    private static func isRequestID(_ id: Any) -> Bool {
        if id is String { return true }
        guard let number = id as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID() && number.doubleValue.isFinite
    }

    private static func response(id: Any, result: [String: Any]) -> Data? {
        json(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func response(id: Any, error: (code: Int, message: String)) -> Data? {
        json(["jsonrpc": "2.0", "id": id, "error": ["code": error.code, "message": error.message]])
    }

    /// One line: JSONSerialization escapes line breaks inside strings. Nil
    /// for what it can't write, rather than its exception.
    private static func json(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

/// `history_search`: the tool's definition and its call.
enum HistorySearchTool {
    static let name = "history_search"

    static var definition: [String: Any] {
        [
            "name": name,
            "title": "Search the project's history",
            "description": """
                Search this project's past Claude conversations (what the user typed and Claude answered, \
                not tool output), across all its worktrees and sessions. Every term must appear in the same \
                message; case and accents are ignored; "double quotes" make a phrase one term. The \
                conversations may be in another language than yours: use their words. Returns dated \
                excerpts, newest first, with the branch and session. A branch name or a PR number finds the \
                conversations about it. When no message holds every term, neighbouring messages of one conversation \
                that do together are returned, and the answer says so. Worth a search before building on earlier work, when the code makes a \
                choice it doesn't explain, and when the user asks why something was decided or dropped: the \
                code may keep no trace of it.
                """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Words or \"phrases\" a matching message holds."],
                    "before": [
                        "type": "string",
                        "description": "Only messages written before this ISO 8601 date or date and time, to see older matches."
                    ],
                    "limit": [
                        "type": "integer", "minimum": 1, "maximum": HistorySearch.maxLimit,
                        "description": "How many messages to show (default \(HistorySearch.defaultLimit))."
                    ]
                ],
                "required": ["query"],
                "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
        ]
    }

    static func call(_ arguments: [String: Any], context: NiruxMCPServer.Context) -> NiruxMCPServer.ToolResult {
        guard let text = arguments["query"] as? String else { return invalid("query must be a string.") }
        var before: Date?
        if let value = arguments["before"], !(value is NSNull) {
            guard let string = value as? String, let date = HistorySearch.parseDate(string, timeZone: context.timeZone) else {
                return invalid("before must be an ISO 8601 date (2026-10-03) or date and time (2026-10-03T15:45:00Z).")
            }
            before = date
        }
        var limit = HistorySearch.defaultLimit
        if let value = arguments["limit"], !(value is NSNull) {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let whole = Int(exactly: number.doubleValue) else { return invalid("limit must be a whole number.") }
            limit = whole
        }
        let query: HistorySearch.Query
        do {
            query = try HistorySearch.Query(text, before: before, limit: limit)
        } catch {
            return invalid((error as? HistorySearch.InvalidQuery)?.reason ?? "The query can't be read.")
        }
        let started = ProcessInfo.processInfo.systemUptime
        var budget = TranscriptSearch.Budget.standard(now: started)
        let scope = HistorySearch.scope(
            workingDirectory: context.workingDirectory, spaceID: context.spaceID,
            stateDirectory: context.stateDirectory, gitPath: context.gitPath
        )
        let transcripts = HistorySearch.transcripts(in: scope, claudeProjects: context.claudeProjects, budget: &budget)
        let outcome = HistorySearch.search(query, in: transcripts, budget: &budget)
        let answer = HistorySearch.render(
            outcome, of: query, transcripts: transcripts, currentSession: context.sessionID, timeZone: context.timeZone
        )
        if let spaceID = context.spaceID {
            HistorySearchUsage.append(
                HistorySearchUsage.Entry(
                    at: Date().timeIntervalSince1970, session: context.sessionID,
                    agent: context.nonEmpty("NIRUX_AGENT_UUID"), workspace: context.nonEmpty("NIRUX_WORKSPACE_ID"),
                    query: text, before: before.map(HistorySearch.isoTimestamp), limit: query.limit,
                    found: outcome.isPassages ? 0 : outcome.total, shown: outcome.hits.count, searched: outcome.searched, isCut: outcome.isCut,
                    milliseconds: Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                ),
                spaceID: spaceID, stateDirectory: context.stateDirectory
            )
        }
        return NiruxMCPServer.ToolResult(text: answer, isError: false)
    }

    private static func invalid(_ reason: String) -> NiruxMCPServer.ToolResult {
        NiruxMCPServer.ToolResult(text: reason, isError: true)
    }
}

/// One line per `history_search` call, to judge whether agents use it:
/// `<state dir>/projects/<space id>/history-search.jsonl`, 0600. Past
/// `maxFileBytes` the file moves to `history-search.1.jsonl`, replacing
/// the previous one. A failed write is dropped: counting never fails a
/// search.
enum HistorySearchUsage {
    static let fileName = "history-search.jsonl"
    static let previousFileName = "history-search.1.jsonl"
    static let maxFileBytes = 2_000_000

    struct Entry: Codable, Equatable {
        var schemaVersion = 1
        /// Epoch seconds.
        var at: TimeInterval
        /// Claude's session.
        var session: String?
        /// The column (`NIRUX_AGENT_UUID`) and workspace.
        var agent: String?
        var workspace: String?
        var query: String
        var before: String?
        var limit: Int
        /// Matching messages; those shown. None found and some shown:
        /// neighbouring messages that hold the terms together.
        var found: Int
        var shown: Int
        /// Conversations read.
        var searched: Int
        var isCut: Bool
        var milliseconds: Int

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "v"
            case at, session, agent, workspace, query, before, limit, found, shown, searched, isCut, milliseconds
        }
    }

    static func fileURL(spaceID: String, stateDirectory: URL) -> URL? {
        SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory)?.appendingPathComponent(fileName)
    }

    static func append(_ entry: Entry, spaceID: String, stateDirectory: URL) {
        guard let url = fileURL(spaceID: spaceID, stateDirectory: stateDirectory),
              var line = try? JSONEncoder().encode(entry) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) + line.count > maxFileBytes {
            _ = rename(url.path, url.deletingLastPathComponent().appendingPathComponent(previousFileName).path)
        }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        _ = line.withUnsafeBytes { write(descriptor, $0.baseAddress, line.count) }
    }
}

/// The server's stdout, one message per line, from any thread. A closed
/// pipe (Claude stopped reading) ends the server.
private final class ServerOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func write(_ reply: Data?) {
        guard var reply else { return }
        reply.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        do {
            try FileHandle.standardOutput.write(contentsOf: reply)
        } catch {
            closed = true
        }
    }
}

/// An agent's tools as its MCP server last read them: read again only
/// once one of their files itself changed (its inode, time or size), as
/// every save, backup and Mission file stirs a folder.
struct ListingReading<Listing: Equatable & Sendable>: Sendable {
    private struct Stamp: Equatable {
        let inode: UInt64
        let modified: timespec
        let size: Int64

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            (inode, modified, size) = (info.st_ino, info.st_mtimespec, info.st_size)
        }

        static func == (lhs: Stamp, rhs: Stamp) -> Bool {
            lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
        }
    }

    let files: [URL]
    private(set) var listing: Listing
    private var stamps: [Stamp?]

    init(files: [URL], listing: Listing) {
        self.files = files
        self.listing = listing
        stamps = files.map { Stamp($0.path) }
    }

    /// What `read` gives when it changed; `read` runs only once a file did.
    mutating func reread(_ read: () -> Listing) -> Listing? {
        let now = files.map { Stamp($0.path) }
        guard now != stamps else { return nil }
        stamps = now
        let was = listing
        listing = read()
        return listing == was ? nil : listing
    }
}
