import Foundation

/// One agent lifecycle event reported by a Claude Code hook or Codex's
/// `notify` command. Written as one JSON line per event to
/// `hook-events.jsonl` in the state directory by `Nirux --hook`, then
/// drained and routed by `AgentHookCenter`.
struct AgentHookEvent: Codable, Equatable {
    struct ReviewedCommit: Codable, Equatable {
        let head: String
        /// Nil on a detached HEAD.
        let branch: String?
    }

    /// Normalized event names. The Claude hooks map 1:1 (PostToolUse and
    /// PostToolUseFailure both mean "the tool call is over"); Codex only
    /// has a single "agent turn complete" notification.
    enum Name: String, Codable {
        case sessionStart, userPromptSubmit, preToolUse, notification, stop, sessionEnd
        case permissionRequest, postToolUse, subagentStart, subagentStop
        /// Auto mode refused a tool call: it ends without a PostToolUse.
        case permissionDenied
        /// The turn ended on an API error (rate limit, auth, overload…):
        /// Claude fires it instead of Stop.
        case stopFailure
        case turnComplete // codex
        /// Not a Claude hook: the receiver reports what became of a
        /// PermissionRequest it held for a sidebar decision.
        case approvalResolved
    }

    let kind: CodingAgent
    let name: Name
    /// NIRUX_AGENT_UUID from the hook process's environment (inherited from
    /// the shell of the column that launched the agent). The receiver drops
    /// events without it (see `AgentHookCLI.isFromNiruxTerminal`); nil only
    /// in queue entries written by older builds.
    let agentUUID: String?
    /// NIRUX_WORKSPACE_ID from the same environment — lets notifications
    /// route events back to their workspace.
    let workspaceID: String?
    /// Claude session_id / Codex thread-id.
    let sessionID: String?
    /// Antigravity: `sessionID` for the conversation in its terminal, its
    /// parent's for a subagent. Nil before agy 1.6.0.
    var rootSessionID: String?
    /// Agent process that fired the hook (`ProcessInstance.hookEmitter`).
    /// Its identity proves the event comes from the column's foreground
    /// agent rather than a nested one sharing its NIRUX_AGENT_UUID. Legacy
    /// queue entries omit it.
    let emitterProcess: ProcessInstance?
    let cwd: String?
    /// Tool name (PreToolUse, PermissionRequest), notification message
    /// (Notification, cleaned), or final assistant message (Codex
    /// turnComplete, truncated).
    let detail: String?
    /// Claude SessionStart `source`: startup, resume, clear, compact, fork.
    /// On UserPromptSubmit, `poll_event` for a message Claude polled in (a
    /// peer's), not one typed at its box.
    let source: String?
    /// Claude tool events (PreToolUse, PermissionRequest, PostToolUse*):
    /// the tool, a short cleaned excerpt of its input (the command, file,
    /// question…), and a key matching a PermissionRequest to the
    /// PostToolUse of the same call. Only the excerpt and key leave the
    /// receiver, never the input itself (but what a question dialog asks:
    /// `dialog`).
    let toolName: String?
    let toolSummary: String?
    let toolKey: String?
    /// On the end of a Claude tool call (PostToolUse*), what tells an agent
    /// going in circles (`AgentCirclingWatch`): how the call ended when it
    /// didn't simply run (an `AgentToolEnd` raw value; a string, so an app
    /// older than its receiver skips an end it doesn't know, not the whole
    /// event), and the program a shell command ran ("swift build"; see
    /// `AgentShellCommand`), and for a command that counts by its exact
    /// text (nothing names it, or `python3 x.py`), what tells its text from
    /// another's (`repeatKey`). Nil from older receivers too.
    let toolEnd: String?
    let toolFamily: String?
    let toolCommandKey: String?
    /// Claude's `tool_use_id` on the events of one tool call (PreToolUse,
    /// PostToolUse*, PermissionDenied): what tells the calls still running.
    let toolUseID: String?
    var notePromptDigest: String?
    var noteChange: ProjectMemory.NoteChange?
    /// Subagent the event came from (Claude `agent_id`); nil on the main
    /// thread.
    let agentID: String?
    /// Claude Notification `notification_type` (permission_prompt,
    /// idle_prompt…); nil from Claude versions that predate it.
    let notificationType: String?
    /// Claude StopFailure `error`: what ended the turn (`rate_limit`,
    /// `overloaded`, `authentication_failed`…). Its details go in `detail`.
    let errorKind: String?
    /// Claude `prompt_id` on UserPromptSubmit and StopFailure: tells the
    /// turn a late StopFailure was about.
    let promptID: String?
    /// Claude session transcript (`transcript_path`), on the turn-level
    /// events only (see `carriesTranscriptPath`): enough to follow the
    /// column's session usage without growing every tool event's line.
    let transcriptPath: String?
    /// Review passes the event starts (`ReviewPass` raw values): from the
    /// prompt on UserPromptSubmit, from the skill on a `Skill` call's
    /// PostToolUse and on its fork's SubagentStart. Only the passes are kept,
    /// never the prompt. Strings, so an app older than its receiver skips a
    /// pass it doesn't know, not the whole event.
    let reviewPasses: [String]?
    /// `reviewPasses`, as the passes Nirux knows.
    var passes: [ReviewPass] { reviewPasses?.compactMap(ReviewPass.init(rawValue:)) ?? [] }
    /// The commit they start on, which the receiver reads as they do: by the
    /// time the app reads the event, another may have come.
    var reviewedCommit: ReviewedCommit?
    /// On UserPromptSubmit, the header line of a Branch Review message the
    /// prompt holds ("Review comments on … from Nirux:"): the comments
    /// pasted went to Claude (docs/design/branch-review.md, section 6.2). Only
    /// that line is kept of the prompt.
    let reviewHeader: String?
    /// On a main-thread Stop, Claude's final message
    /// (`last_assistant_message`), as `TurnEndText.excerpt` bounds it: what
    /// tells a turn that asks the user something from one that is done
    /// (see `TurnEndVerdict`). On Codex's turn complete, its
    /// `last-assistant-message`, bounded alike, for Nirux Cloud. Nil
    /// elsewhere, from Claude versions without
    /// it, for an agent on another account (`TurnEndText.usesOtherAccount`),
    /// for a headless `claude -p` (`TurnEndText.isHeadless`), and when the
    /// receiver or the app drops it (see `TurnEndMarker`).
    var finalMessage: String?
    /// The question a main-thread Stop's message ends on
    /// (`TurnEndText.lastQuestion`), on any account: no model reads it.
    var lastQuestion: String?
    /// `TurnEndText.withheldExcerpt` of the message `finalMessage` bounds.
    /// Nil from older receivers too.
    var withheldMessage: String?
    var finalWords: TurnEndText.FinalWords? {
        finalMessage.map { message in
            let withheld = withheldMessage ?? TurnEndText.withheldExcerpt(message)
            return TurnEndText.FinalWords(text: withheld ?? message, heldSecret: withheld != nil)
        }
    }
    /// On a main-thread SessionStart or Stop: whether
    /// this `claude` runs on the login Nirux's own `claude -p` uses
    /// (`TurnEndText.agentOnNiruxAccount`), which only the receiver can
    /// tell, from the agent's environment. The CI failure triage sends
    /// nothing to a model for a workspace whose agent is elsewhere. Nil
    /// from older receivers and on other events: not known to be.
    var onNiruxAccount: Bool?
    /// On a Stop, Claude's `stop_hook_active`: the turn went on because a
    /// Stop hook blocked its end, and this is the end of that continuation
    /// (the end of the turn, unless a hook blocks again).
    let stopHookActive: Bool?
    /// The agent the event says is at work: one its session started.
    var workingAgent: SessionAgent?
    /// On a Stop, the subagents its `background_tasks` still lists at work,
    /// empty once none is; on Antigravity's, empty once nothing works. Nil
    /// from older receivers and on other events.
    var listedAgents: [SessionAgent]?
    /// The ids of the subagents Claude lists at work (their `agent_id`), on a
    /// SubagentStop too, the one that stops included: a review run in the
    /// background outlives the turn that started it.
    var backgroundAgents: [String]?
    /// On a Stop, whether its `background_tasks` lists any work still going
    /// on: a command run in the background too. Nil as for `backgroundAgents`.
    var hasBackgroundWork: Bool?
    /// On a StopFailure, whether Claude's words name the plan's usage limit:
    /// a `rate_limit` may be the servers' for a moment. Nil from older
    /// receivers and on other events.
    var reachedUsageLimit: Bool?
    /// On a StopFailure, whether Claude's words say the Mac's sleep cut the
    /// reply: its kind is any server error's. Nil as for `reachedUsageLimit`.
    var cutBySleep: Bool?
    /// On a StopFailure, whether Claude's words say it lost its connection.
    /// Nil as for `reachedUsageLimit`.
    var lostConnection: Bool?
    /// On a Codex turn end whose thread holds one message, its
    /// `CodexLaunch.promptDigest`, never the text: it proves the thread its
    /// launch prompt started (a fork holds the forked ones too). Nil from
    /// older receivers.
    var soleInputDigest: String?
    /// The same digest of the last message Codex's thread holds, the one its
    /// turn's end answers (Codex lists them all), and whether Nirux may have
    /// written it. Nil from older receivers.
    var lastInputDigest: String?
    var lastInputByNirux: Bool?
    /// Sidebar approval (see `PermissionApproval`): on a PermissionRequest,
    /// the request ID and deadline (epoch seconds) the receiver waits
    /// under; on approvalResolved, the request and what became of it.
    var approvalRequestID: String?
    var approvalDeadline: TimeInterval?
    /// The call's exact text, as the receiver checked it.
    var approvalText: String?
    var approvalOutcome: PermissionApproval.Outcome?
    /// The permission target and whether its label covers the whole prompt (LoopLog).
    var promptTarget: String?
    var promptExact: Bool?
    /// The session mode reported by a Claude hook.
    var permissionMode: String?
    /// On the PermissionRequest of a question dialog (AskUserQuestion):
    /// its questions and the options each offers, bounded, for the row of
    /// its task. Nil from older receivers, and from a line this build
    /// can't read: its event is kept.
    @ReadOrNil var dialog: AgentDialog? = nil
    /// Receiver-side timestamp (epoch seconds) — the emitter's clock and
    /// timezone are irrelevant.
    let timestamp: TimeInterval

    /// In the agent's own directory: the workspace's git context follows its
    /// focused column. Nothing out of a repository. No `git status`: the agent
    /// waits, and Claude Code drops a typed prompt's hook after 30 seconds.
    mutating func readReviewedCommit() {
        guard reviewPasses != nil, let cwd,
              let names = GitCommand.output(["rev-parse", "HEAD", "--symbolic-full-name", "HEAD"], cwd: cwd, timeout: 20)?.split(separator: "\n"),
              names.count == 2 else { return }
        let heads = "refs/heads/"
        reviewedCommit = ReviewedCommit(head: String(names[0]), branch: names[1].hasPrefix(heads) ? String(names[1].dropFirst(heads.count)) : nil)
    }

    /// Parse the JSON payload a hook receives (Claude: stdin, Codex: last
    /// argv) into an event. Returns nil for payloads we don't care about —
    /// unknown events are ignored, never errors.
    init?(
        kind: CodingAgent,
        payload: [String: Any],
        env: [String: String],
        now: TimeInterval,
        emitterProcess: ProcessInstance? = nil
    ) {
        self.kind = kind
        agentUUID = env["NIRUX_AGENT_UUID"]
        workspaceID = env["NIRUX_WORKSPACE_ID"]
        timestamp = now
        self.emitterProcess = emitterProcess

        switch kind {
        case .claude:
            guard let hookName = payload["hook_event_name"] as? String,
                  let name = Self.claudeName(hookName) else { return nil }
            self.name = name
            noteChange = ProjectMemory.noteChange(payload, environment: env)
            if name == .userPromptSubmit, let prompt = payload["prompt"] as? String, prompt.hasPrefix("[Nirux] ") {
                notePromptDigest = CodexLaunch.promptDigest(prompt)
            }
            sessionID = payload["session_id"] as? String
            let cwd = payload["cwd"] as? String
            self.cwd = cwd
            source = [.sessionStart, .userPromptSubmit].contains(name) ? payload["source"] as? String : nil
            agentID = (payload["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            permissionMode = (payload["permission_mode"] as? String).flatMap { AgentText.clean($0, maxLength: 40) }
            let toolName = [.preToolUse, .permissionRequest, .postToolUse].contains(name)
                ? payload["tool_name"] as? String
                : nil
            self.toolName = toolName
            if let toolName, name != .preToolUse {
                let input = payload["tool_input"] as? [String: Any] ?? [:]
                toolSummary = AgentToolInput.summary(
                    toolName: toolName, input: input, cwd: cwd, home: env["HOME"]
                )
                toolKey = AgentToolInput.key(toolName: toolName, input: input)
                if name == .permissionRequest, toolName == "AskUserQuestion" {
                    dialog = AgentDialog(toolInput: input)
                }
                if name == .permissionRequest {
                    (promptTarget, promptExact) = Self.promptTarget(toolName: toolName, input: input, cwd: cwd)
                }
            } else {
                toolSummary = nil
                toolKey = nil
            }
            toolUseID = [.preToolUse, .postToolUse, .permissionDenied].contains(name)
                ? (payload["tool_use_id"] as? String).flatMap { AgentText.clean($0, maxLength: 80) }
                : nil
            if let toolName, name == .postToolUse {
                let command = AgentToolInput.shellTools.contains(toolName)
                    ? ((payload["tool_input"] as? [String: Any])?["command"] as? String).map(AgentShellCommand.init)
                    : nil
                toolEnd = AgentToolOutcome.end(hookName: hookName, payload: payload, command: command)?.rawValue
                toolFamily = command?.family
                toolCommandKey = command.flatMap { $0.countsByText ? $0.repeatKey : nil }
            } else {
                toolEnd = nil
                toolFamily = nil
                toolCommandKey = nil
            }
            transcriptPath = Self.carriesTranscriptPath(name)
                ? (payload["transcript_path"] as? String).flatMap(Self.validTranscriptPath)
                : nil
            notificationType = name == .notification ? payload["notification_type"] as? String : nil
            errorKind = name == .stopFailure
                ? (payload["error"] as? String).flatMap { AgentText.clean($0, maxLength: 40) }
                : nil
            promptID = [.userPromptSubmit, .stopFailure].contains(name)
                ? (payload["prompt_id"] as? String).flatMap { AgentText.clean($0, maxLength: 80) }
                : nil
            reviewHeader = name == .userPromptSubmit
                ? (payload["prompt"] as? String).flatMap(BranchReview.agentMessageHeader(in:))
                : nil
            let said = name == .stop && agentID == nil && !TurnEndText.isHeadless(env) ? payload["last_assistant_message"] as? String : nil
            lastQuestion = said.flatMap { TurnEndText.lastQuestion(of: $0) }
            let message = TurnEndText.usesOtherAccount(env) ? nil : said
            finalMessage = message.flatMap { TurnEndText.excerpt($0) }
            withheldMessage = message.flatMap(TurnEndText.withheldExcerpt)
            stopHookActive = name == .stop ? payload["stop_hook_active"] as? Bool : nil
            workingAgent = SessionAgent.working(claude: payload, at: name, now: now)
            listedAgents = name == .stop ? SessionAgent.listed(claude: payload, at: now) : nil
            backgroundAgents = [.stop, .subagentStop].contains(name) ? SessionAgent.listed(claude: payload, at: now)?.map(\.id) : nil
            hasBackgroundWork = name == .stop ? (payload["background_tasks"] as? [[String: Any]]).map { !$0.isEmpty } : nil
            let errorTexts = name == .stopFailure ? ["error_details", "last_assistant_message"].compactMap { payload[$0] as? String } : nil
            reachedUsageLimit = errorTexts?.contains(where: BranchReview.isUsageLimit)
            let isServerError = payload["error"] as? String == "server_error"
            let says = { (words: [String]) in errorTexts?.contains { text in isServerError && words.contains(where: text.contains) } }
            cutBySleep = says(Self.sleepCuts)
            lostConnection = says(Self.connectionLosses)
            reviewPasses = switch name {
            case .userPromptSubmit:
                (payload["prompt"] as? String).flatMap(ReviewPass.passes(inPrompt:))?.map(\.rawValue)
            // A Skill call that failed (PostToolUseFailure) ran nothing.
            case .postToolUse where toolName == "Skill" && hookName == "PostToolUse":
                ((payload["tool_input"] as? [String: Any])?["skill"] as? String)
                    .flatMap(ReviewPass.passes(inSkill:))?.map(\.rawValue)
            case .subagentStart:
                (workingAgent?.name).flatMap { $0.hasPrefix("/") ? ReviewPass.passes(inSkill: String($0.dropFirst())) : nil }?.map(\.rawValue)
            default:
                nil
            }
            switch name {
            case .notification:
                detail = (payload["message"] as? String).flatMap { AgentText.clean($0, maxLength: 300) }
            case .stopFailure:
                // The error as the terminal showed it.
                detail = ((payload["error_details"] as? String) ?? (payload["last_assistant_message"] as? String))
                    .flatMap { AgentText.clean($0, maxLength: 300) }
            default:
                detail = toolName
            }
        case .codex:
            // notify receives e.g. {"type":"agent-turn-complete","thread-id":…,
            // "cwd":…,"last-assistant-message":…}
            guard let type = payload["type"] as? String, type == "agent-turn-complete" else { return nil }
            name = .turnComplete
            sessionID = payload["thread-id"] as? String
            let inputs = payload["input-messages"] as? [String]
            if let last = inputs?.last, last.hasPrefix("[Nirux] ") { notePromptDigest = CodexLaunch.promptDigest(last) }
            lastInputDigest = inputs?.last.map(CodexLaunch.promptDigest)
            lastInputByNirux = inputs?.last.map(SpaceKnowledge.isTypedByNirux)
            soleInputDigest = inputs?.count == 1 ? lastInputDigest : nil
            cwd = payload["cwd"] as? String
            source = nil
            let message = payload["last-assistant-message"] as? String
            detail = message.map { String($0.prefix(500)) }
            finalMessage = message.flatMap { TurnEndText.excerpt($0) }
            withheldMessage = message.flatMap(TurnEndText.withheldExcerpt)
            toolName = nil
            toolSummary = nil
            toolKey = nil
            toolEnd = nil
            toolFamily = nil
            toolCommandKey = nil
            toolUseID = nil
            agentID = nil
            notificationType = nil
            errorKind = nil
            promptID = nil
            transcriptPath = nil
            reviewPasses = nil
            reviewHeader = nil
            stopHookActive = nil
        case .agy:
            // Which conversation, and where: never its prompt (lastUserInput).
            // Stop captures --continue and /resume conversations. Before agy
            // 1.6.0 a subagent's events look the same:
            // ForegroundSessionTracker filters them.
            let conversation = payload["conversationId"] as? String
            let root = payload["rootConversationId"] as? String
            let subagent = root == conversation || root == nil ? nil : conversation
            let isIdle = payload["fullyIdle"] as? Bool
            let invoked = SessionAgent.invoked(agy: payload, at: now)
            guard let hookName = payload["hookEventName"] as? String,
                  let name: Name = switch hookName {
                  case "SessionStart": subagent == nil ? .sessionStart : .subagentStart
                  // One whose own work goes on takes another turn, and tells no start then.
                  case "Stop": subagent == nil ? .stop : isIdle == false ? nil : .subagentStop
                  case "PostToolUse": invoked == nil ? nil : .postToolUse
                  default: nil
                  }
            else { return nil }
            self.name = name
            sessionID = conversation
            rootSessionID = root
            workingAgent = name == .subagentStart ? subagent.map { SessionAgent(id: $0, startedAt: now) } : invoked
            listedAgents = name == .stop && isIdle == true ? [] : nil
            cwd = payload["cwd"] as? String
            source = nil
            detail = nil
            toolName = nil
            toolSummary = nil
            toolKey = nil
            toolEnd = nil
            toolFamily = nil
            toolCommandKey = nil
            toolUseID = nil
            agentID = subagent
            notificationType = nil
            errorKind = nil
            promptID = nil
            transcriptPath = nil
            reviewPasses = nil
            reviewHeader = nil
            finalMessage = nil
            stopHookActive = nil
        case .grok, .gemini, .opencode:
            return nil
        }
    }

    /// The main-thread SessionStart and Stop, where the receiver says which
    /// account the agent runs on (`onNiruxAccount`): a `claude` started
    /// before Nirux, which sends no SessionStart, says so at its first turn
    /// end. Not UserPromptSubmit: Claude waits for that hook before it goes
    /// on, and the check reads several files.
    var reportsAccount: Bool {
        kind == .claude && agentID == nil && [.sessionStart, .stop].contains(name)
    }

    /// Claude's words, after "API Error: ", for a request the Mac's sleep cut.
    private static let sleepCuts = ["Your computer went to sleep", "Connection lost while your computer was asleep"]

    /// Its words for one the network cut or never let out. A refused
    /// connection (a firewall, a proxy) isn't one.
    private static let connectionLosses = [
        "Connection lost mid-response", "Connection lost before a response", "Connection to the API was lost", "Can't reach the API server",
        "No internet route", "Unable to connect to API. Check your internet connection"
    ]

    /// What only the receiver can tell, from the agent's environment: on
    /// the events that report it, whether the agent runs on the login
    /// Nirux's own `claude -p` uses; and the final message kept only where
    /// a running Nirux reads final messages: Claude's for such an agent,
    /// Codex's from any, since only Nirux Cloud reads it.
    mutating func applyAccount(
        environment: [String: String], markers directory: URL = TurnEndMarker.directory,
        running: (pid_t) -> ProcessInstance? = ProcessInstance.running(pid:),
        read: (String) -> Data? = { FileManager.default.contents(atPath: $0) }
    ) {
        if reportsAccount {
            onNiruxAccount = TurnEndText.agentOnNiruxAccount(
                environment: environment, cwd: cwd, home: environment["HOME"] ?? NSHomeDirectory(),
                markers: directory, running: running, read: read
            )
        }
        guard finalMessage != nil else { return }
        let kept = switch kind {
        case .claude: onNiruxAccount == true && TurnEndMarker.allowsMessage(environment: environment, in: directory, running: running)
        case .codex: TurnEndMarker.readsMessages(in: directory, running: running)
        case .agy, .grok, .gemini, .opencode: false
        }
        if !kept { (finalMessage, withheldMessage) = (nil, nil) }
    }

    /// What a permission prompt is about: the program a shell command runs
    /// (nil when nothing names it), a fetch's domain, whether a file tool
    /// reaches outside the folder. `exact`: a line naming the target covers
    /// exactly what prompted. A shell command must then be that program as
    /// typed, alone, its options after the subcommand (`git -C app status`
    /// or `rm x && swift build` aren't); nothing was cut or cleaned.
    static func promptTarget(toolName: String, input: [String: Any], cwd: String?) -> (target: String?, exact: Bool) {
        let raw: String?
        var exact = true
        switch toolName {
        case _ where AgentToolInput.shellTools.contains(toolName):
            guard let command = input["command"] as? String else { return (nil, false) }
            if let wrapper = privilegeWrapper(in: command) {
                (raw, exact) = (wrapper, false)
            } else {
                raw = AgentShellCommand(command).family
                exact = raw.map { isWhole(command, startingWith: $0) } ?? false
            }
        case "WebFetch":
            raw = (input["url"] as? String).flatMap(URL.init(string:))?.host?.lowercased()
        case "Edit", "MultiEdit", "Write", "Read", "NotebookEdit":
            guard let path = (input["file_path"] ?? input["notebook_path"]) as? String, let cwd, !cwd.isEmpty else { return (nil, false) }
            raw = !path.hasPrefix("/") || path.hasPrefix(cwd + "/") ? "in the folder" : "outside the folder"
        default:
            raw = nil
        }
        let target = raw.flatMap { AgentText.clean($0, maxLength: 80) }
        return (target, exact && target != nil && target == raw)
    }

    /// `sudo`, `doas` or `su` where a command starts, by name or path:
    /// run as another user, a command is that, whatever it runs.
    static func privilegeWrapper(in command: String) -> String? {
        for part in command.components(separatedBy: CharacterSet(charactersIn: ";&|()\n")) {
            // Past `NAME=value` assignments.
            guard let first = part.split(whereSeparator: { $0 == " " || $0 == "\t" }).first(where: { !$0.contains("=") }) else { continue }
            let name = first.split(separator: "/").last.map(String.init) ?? ""
            if ["sudo", "doas", "su"].contains(name) { return name }
        }
        return nil
    }

    /// `command` is `family` as typed, then only its own arguments: no
    /// other command, no redirection, no substitution.
    static func isWhole(_ command: String, startingWith family: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == family || trimmed.hasPrefix(family + " ") else { return false }
        return !["&", "|", ";", "\n", "$(", "`", ">", "<"].contains(where: trimmed.contains)
    }

    /// Events that bind or confirm the column's session — where its
    /// transcript is worth knowing.
    static func carriesTranscriptPath(_ name: Name) -> Bool {
        [.sessionStart, .userPromptSubmit, .stop, .stopFailure].contains(name)
    }

    /// An absolute `.jsonl` path, or nil.
    static func validTranscriptPath(_ path: String) -> String? {
        path.hasPrefix("/") && path.hasSuffix(".jsonl") && !path.contains("\0") ? path : nil
    }

    private static func claudeName(_ hookName: String) -> Name? {
        switch hookName {
        case "SessionStart": return .sessionStart
        case "UserPromptSubmit": return .userPromptSubmit
        case "PreToolUse": return .preToolUse
        case "PermissionRequest": return .permissionRequest
        case "PostToolUse", "PostToolUseFailure": return .postToolUse
        case "PermissionDenied": return .permissionDenied
        case "Notification": return .notification
        case "SubagentStart": return .subagentStart
        case "SubagentStop": return .subagentStop
        case "Stop": return .stop
        case "StopFailure": return .stopFailure
        case "SessionEnd": return .sessionEnd
        default: return nil
        }
    }

    /// Direct construction (tests, synthesized events).
    init(
        kind: CodingAgent,
        name: Name,
        agentUUID: String? = nil,
        workspaceID: String? = nil,
        sessionID: String? = nil,
        emitterProcess: ProcessInstance? = nil,
        cwd: String? = nil,
        detail: String? = nil,
        source: String? = nil,
        toolName: String? = nil,
        toolSummary: String? = nil,
        toolKey: String? = nil,
        toolEnd: String? = nil,
        toolFamily: String? = nil,
        toolCommandKey: String? = nil,
        toolUseID: String? = nil,
        agentID: String? = nil,
        notificationType: String? = nil,
        errorKind: String? = nil,
        promptID: String? = nil,
        transcriptPath: String? = nil,
        reviewPasses: [String]? = nil,
        reviewHeader: String? = nil,
        finalMessage: String? = nil,
        stopHookActive: Bool? = nil,
        onNiruxAccount: Bool? = nil,
        approvalRequestID: String? = nil,
        approvalDeadline: TimeInterval? = nil,
        approvalText: String? = nil,
        approvalOutcome: PermissionApproval.Outcome? = nil,
        timestamp: TimeInterval = 0
    ) {
        self.kind = kind
        self.name = name
        self.agentUUID = agentUUID
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.emitterProcess = emitterProcess
        self.cwd = cwd
        self.detail = detail
        self.source = source
        self.toolName = toolName
        self.toolSummary = toolSummary
        self.toolKey = toolKey
        self.toolEnd = toolEnd
        self.toolFamily = toolFamily
        self.toolCommandKey = toolCommandKey
        self.toolUseID = toolUseID
        self.agentID = agentID
        self.notificationType = notificationType
        self.errorKind = errorKind
        self.promptID = promptID
        self.transcriptPath = transcriptPath
        self.reviewPasses = reviewPasses
        self.reviewHeader = reviewHeader
        self.finalMessage = finalMessage
        self.stopHookActive = stopHookActive
        self.onNiruxAccount = onNiruxAccount
        self.approvalRequestID = approvalRequestID
        self.approvalDeadline = approvalDeadline
        self.approvalText = approvalText
        self.approvalOutcome = approvalOutcome
        self.timestamp = timestamp
    }

    /// The receiver's report on the sidebar approval of `request`.
    static func approvalResolved(
        _ request: AgentHookEvent,
        outcome: PermissionApproval.Outcome,
        now: TimeInterval
    ) -> AgentHookEvent {
        AgentHookEvent(
            kind: request.kind,
            name: .approvalResolved,
            agentUUID: request.agentUUID,
            workspaceID: request.workspaceID,
            sessionID: request.sessionID,
            emitterProcess: request.emitterProcess,
            cwd: request.cwd,
            detail: request.toolName,
            toolName: request.toolName,
            agentID: request.agentID,
            approvalRequestID: request.approvalRequestID,
            approvalOutcome: outcome,
            timestamp: now
        )
    }
}

/// Entry point for `Nirux --hook claude|codex [payload-json]` — the command
/// registered in ~/.claude/settings.json hooks and ~/.codex/config.toml
/// `notify`. Reads the payload, appends one JSON line to the events file,
/// exits. Must be fast and must NEVER fail loudly: a non-zero exit from a
/// sync hook surfaces inside the agent's UI.
enum AgentHookCLI {
    static func run(kind: CodingAgent, payload: String?) -> Int32 {
        // Claude runs each hook under a shell it kills when it gives up on
        // the hook (an interrupted turn): this process is then reparented.
        // Read first, before anything slow.
        let parent = getppid()
        let raw: [String: Any]
        if kind == .codex {
            guard let payload,
                  let data = payload.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return 0 }
            raw = dict
        } else {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return 0 }
            raw = dict
        }

        let env = ProcessInfo.processInfo.environment
        guard isFromNiruxTerminal(env: env) else { return 0 }
        // Grok can run the hooks from ~/.claude/settings.json with a Claude-compatible payload.
        if kind == .claude, env["GROK_HOOK_EVENT"] != nil { return 0 }
        let now = Date().timeIntervalSince1970
        let emitterProcess = ProcessInstance.hookEmitter(for: kind)
        let launch = emitterProcess.map { ProcessSnapshot.arguments(of: $0.pid, maxArgs: 256) } ?? []
        // The space's facts and its bricks about a file the agent just
        // opened, for it to read (see KnowledgeHook): never on a
        // PermissionRequest.
        var knowledge = SpaceKnowledge.hookOutput(kind: kind, payload: raw, environment: env, launch: launch, now: now)
        if kind == .agy {
            knowledge = AgyRoleHook.output(payload: raw, environment: env, launch: launch, after: knowledge)
            knowledge = AgyMessageHook.output(payload: raw, from: emitterProcess, after: knowledge, now: now)
        }
        // A review's fork gets its list with the facts.
        if kind == .claude, raw["hook_event_name"] as? String == "SubagentStart" {
            knowledge = contexts([ReviewChecklist.subagentStartOutput(raw, environment: env, now: now), knowledge], at: "SubagentStart")
        }
        guard var event = AgentHookEvent(
            kind: kind,
            payload: raw,
            env: env,
            now: now,
            emitterProcess: emitterProcess
        ) else {
            if let knowledge { try? FileHandle.standardOutput.write(contentsOf: knowledge) }
            return 0
        }
        event.applyAccount(environment: env)
        event.readReviewedCommit()

        let channel = PermissionApprovalChannel.standard
        // The watch comes before the request shows in the queue: from then
        // on the app holds it, and Claude giving up on the hook must still
        // be reported. Without a watch the request isn't held.
        guard event.name == .permissionRequest, parent > 1,
              let wait = PermissionApprovalWait.prepare(payload: raw, env: env, now: now, isAppListening: {
                  channel.isAppListening()
              }),
              let termination = TerminationWatch()
        else {
            append(event)
            ReviewChecklist.noteReviewStart(event, payload: raw, environment: env, now: now)
            // Queued first, so the app hears of the session before the ledger
            // is read: a Mission child's claude whose conversation lacks the
            // answers its questions got gets them back as context. Not a
            // `claude -p` its agent runs, which inherits the terminal's
            // variables.
            if event.name == .sessionStart, event.agentID == nil, !TurnEndText.isHeadless(env),
               let answers = MissionAnswerContext.hookOutput(source: event.source, environment: env) {
                knowledge = contexts([answers, knowledge], at: "SessionStart")
            }
            if let knowledge { try? FileHandle.standardOutput.write(contentsOf: knowledge) }
            return 0
        }
        defer { termination.stop() }
        event.approvalRequestID = wait.requestID
        event.approvalDeadline = wait.deadline
        event.approvalText = wait.text
        append(event)

        let outcome = waitForDecision(wait, on: channel, parent: parent, terminated: termination.terminated)
        // Reported before the decision reaches Claude, so it precedes the
        // events the decision causes (PostToolUse) in the queue.
        append(.approvalResolved(event, outcome: outcome, now: Date().timeIntervalSince1970))
        let behavior: PermissionApproval.Behavior? = switch outcome {
        case .allow: .allow
        case .deny: .deny
        case .release, .expired, .invalid: nil
        }
        if let behavior, let output = PermissionApproval.hookOutput(for: behavior) {
            try? FileHandle.standardOutput.write(contentsOf: output)
        }
        return 0
    }

    /// Waits on a monotonic clock, so a wall-clock step never stretches
    /// the wait; stops early once Claude abandons the hook (see
    /// `TerminationWatch`) or the app that would answer is gone (checked
    /// about once a second).
    private static func waitForDecision(
        _ wait: PermissionApprovalWait,
        on channel: PermissionApprovalChannel,
        parent: pid_t,
        terminated: SignalFlag
    ) -> PermissionApproval.Outcome {
        let start = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        var checks = 0
        return wait.waitForDecision(
            on: channel,
            now: { wait.startedAt + Double(clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1e9 },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            isAbandoned: {
                checks += 1
                if terminated.isRaised || getppid() != parent { return true }
                return checks % 10 == 0 && !channel.isAppListening()
            }
        )
    }

    /// Claude abandons a hook with SIGTERM (then SIGKILL): caught, so the
    /// report still goes out and the app drops the request at once.
    private struct TerminationWatch {
        let terminated = SignalFlag()
        private let source: DispatchSourceSignal

        /// SIGTERM is ignored only once the source that sees it is
        /// registered: ignored any earlier, one could be lost, and the
        /// request held for a Claude that gave up. Until then it ends the
        /// process, with nothing queued. Nil if the source doesn't register
        /// in time (it takes microseconds; nothing here may hang the hook).
        init?() {
            source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            let registered = DispatchSemaphore(value: 0)
            source.setRegistrationHandler { registered.signal() }
            source.setEventHandler { [terminated] in terminated.raise() }
            source.resume()
            guard registered.wait(timeout: .now() + 1) == .success else {
                source.cancel()
                return nil
            }
            signal(SIGTERM, SIG_IGN)
        }

        func stop() {
            source.cancel()
        }
    }

    /// Set from a signal handler's queue, read by the waiting loop.
    private final class SignalFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false

        func raise() {
            lock.lock()
            raised = true
            lock.unlock()
        }

        var isRaised: Bool {
            lock.lock()
            defer { lock.unlock() }
            return raised
        }
    }

    /// Only Nirux terminals export NIRUX_AGENT_UUID. An event without it
    /// can't be routed to a column; queueing it would only put an
    /// "External agent" row in the activity feed. The installed hook
    /// commands already skip launching Nirux then; this drops events from
    /// hook entries written by older builds (until the next launch
    /// refreshes them) and from manual invocations. Check it only after
    /// reading stdin: Claude reports a hook that exits before taking its
    /// whole payload as failed (EPIPE).
    static func isFromNiruxTerminal(env: [String: String]) -> Bool {
        env["NIRUX_AGENT_UUID"]?.isEmpty == false
    }

    /// Claude reads one answer of a hook: the contexts of `answers` in one,
    /// for `event`; nil for none.
    static func contexts(_ answers: [Data?], at event: String) -> Data? {
        let texts = answers.compactMap { answer -> String? in
            let object = answer.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            return (object?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String
        }
        return texts.isEmpty ? nil : KnowledgeHook.claudeContext(texts.joined(separator: "\n\n"), at: event)
    }

    /// Append one JSON line (`QueueFile`). Lines are small: a Stop's final
    /// message excerpt (`TurnEndText.excerpt`, 3,000 characters) and a
    /// question dialog at its bounds (`AgentDialog.bounded`, a few
    /// thousand) are the largest.
    private static func append(_ event: AgentHookEvent) {
        guard var line = try? JSONEncoder().encode(event) else { return }
        line.append(0x0A) // \n
        _ = QueueFile.append(line, to: AgentHookCenter.eventsURL)
    }
}
