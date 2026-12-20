import XCTest
@testable import Nirux

final class AgentHookEventTests: XCTestCase {
    private let env = ["NIRUX_AGENT_UUID": "uuid-1", "NIRUX_WORKSPACE_ID": "ws-1"]

    /// Antigravity's hooks say which conversation, and where: never its
    /// prompt.
    func testAgyHooksSayOnlyWhichConversation() throws {
        let payload: [String: Any] = [
            "hookEventName": "SessionStart", "conversationId": "c1", "cwd": "/w",
            "lastUserInput": "the user's prompt", "transcriptPath": "/t/transcript_full.jsonl"
        ]
        let event = try XCTUnwrap(AgentHookEvent(kind: .agy, payload: payload, env: ["NIRUX_AGENT_UUID": "u"], now: 1))
        XCTAssertEqual(event.name, .sessionStart)
        XCTAssertEqual(event.sessionID, "c1")
        XCTAssertEqual(event.cwd, "/w")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(event), as: UTF8.self).contains("the user's prompt"))
        let stop = try XCTUnwrap(AgentHookEvent(
            kind: .agy,
            payload: [
                "hookEventName": "Stop", "conversationId": "c2", "rootConversationId": "c1", "cwd": "/w",
                "lastUserInput": "secret"
            ],
            env: ["NIRUX_AGENT_UUID": "u"],
            now: 2
        ))
        XCTAssertEqual(stop.name, .stop)
        XCTAssertEqual(stop.sessionID, "c2")
        XCTAssertEqual(stop.rootSessionID, "c1")
        XCTAssertNil(event.rootSessionID, "before agy 1.6.0")
        XCTAssertEqual(stop.cwd, "/w")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(stop), as: UTF8.self).contains("secret"))
        XCTAssertNil(AgentHookEvent(kind: .agy, payload: ["hookEventName": "PreToolUse", "conversationId": "c3"], env: [:], now: 3))
    }

    /// Cut first, the key would lose its first line and go as plain text.
    /// The Mac's own reading of the turn's end keeps the agent's words.
    func testALongFinalMessageIsCutForNiruxCloudOnceItsSecretsAreWithheld() throws {
        let key = ["-----BEGIN RSA PRIVATE KEY-----"] + Array(repeating: String(repeating: "MIIE", count: 16), count: 50) + ["-----END RSA PRIVATE KEY-----"]
        let words = ([String(repeating: "Checked. ", count: 80)] + key + ["Shall I keep it?"]).joined(separator: "\n")
        for (kind, payload) in [
            (CodingAgent.claude, ["hook_event_name": "Stop", "session_id": "s", "last_assistant_message": words]),
            (.codex, ["type": "agent-turn-complete", "thread-id": "t", "last-assistant-message": words])
        ] {
            var event = try XCTUnwrap(AgentHookEvent(kind: kind, payload: payload, env: env, now: 1))
            let said = try XCTUnwrap(event.finalWords)
            XCTAssertTrue(said.heldSecret)
            XCTAssertFalse(said.text.contains("MIIE"), said.text)
            XCTAssertTrue(said.text.hasSuffix("Shall I keep it?"), said.text)
            XCTAssertEqual(event.finalMessage, TurnEndText.excerpt(words))
            let older = AgentHookEvent(kind: kind, name: event.name, finalMessage: "The key:\nAKIAIOSFODNN7EXAMPLE")
            XCTAssertEqual(older.finalWords, .init(text: "The key:\n[withheld: it looks like a secret]", heldSecret: true), "an older receiver's")
            event.applyAccount(environment: [:], markers: URL(fileURLWithPath: "/nonexistent"), running: { _ in nil }, read: { _ in nil })
            XCTAssertNil(event.withheldMessage, "dropped with the message")
        }
    }

    func testClaudePreToolUse() {
        let payload: [String: Any] = [
            "hook_event_name": "PreToolUse",
            "session_id": "sess-42",
            "cwd": "/tmp/proj",
            "tool_name": "Bash"
        ]
        let event = AgentHookEvent(kind: .claude, payload: payload, env: env, now: 1000)
        XCTAssertEqual(event?.name, .preToolUse)
        XCTAssertEqual(event?.kind, .claude)
        XCTAssertEqual(event?.agentUUID, "uuid-1")
        XCTAssertEqual(event?.workspaceID, "ws-1")
        XCTAssertEqual(event?.sessionID, "sess-42")
        XCTAssertEqual(event?.cwd, "/tmp/proj")
        XCTAssertEqual(event?.detail, "Bash")
        XCTAssertEqual(event?.timestamp, 1000)
    }

    func testClaudeLifecycleEvents() {
        let cases: [(String, AgentHookEvent.Name)] = [
            ("SessionStart", .sessionStart),
            ("UserPromptSubmit", .userPromptSubmit),
            ("Notification", .notification),
            ("Stop", .stop),
            ("SessionEnd", .sessionEnd)
        ]
        for (hookName, expected) in cases {
            let payload: [String: Any] = ["hook_event_name": hookName, "session_id": "s", "cwd": "/x"]
            let event = AgentHookEvent(kind: .claude, payload: payload, env: env, now: 1)
            XCTAssertEqual(event?.name, expected, hookName)
        }
    }

    func testClaudeNotificationMessageCaptured() {
        let payload: [String: Any] = [
            "hook_event_name": "Notification",
            "message": "Claude needs your permission to use Bash"
        ]
        let event = AgentHookEvent(kind: .claude, payload: payload, env: env, now: 1)
        XCTAssertEqual(event?.detail, "Claude needs your permission to use Bash")
    }

    func testUnknownClaudeHookIgnored() {
        let payload: [String: Any] = ["hook_event_name": "PreCompact", "session_id": "s"]
        XCTAssertNil(AgentHookEvent(kind: .claude, payload: payload, env: env, now: 1))
        XCTAssertNil(AgentHookEvent(kind: .claude, payload: ["nope": 1], env: env, now: 1))
    }

    // MARK: - Permission, tool and notification details

    private func claudeEvent(_ payload: [String: Any], env: [String: String]? = nil) -> AgentHookEvent? {
        AgentHookEvent(kind: .claude, payload: payload, env: env ?? self.env, now: 7)
    }

    func testPermissionRequestCapturesCleanExcerptAndCallKey() throws {
        let command = "git push origin main\n\u{1B}[31mrm -rf build\u{202E}"
        let request = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PermissionRequest",
            "session_id": "s",
            "tool_name": "Bash",
            "tool_input": ["command": command, "description": "Push"],
            "agent_id": "sub-1"
        ]))
        XCTAssertEqual(request.name, .permissionRequest)
        XCTAssertEqual(request.toolName, "Bash")
        XCTAssertEqual(request.detail, "Bash")
        XCTAssertEqual(request.toolSummary, "git push origin main [31mrm -rf build")
        XCTAssertEqual(request.agentID, "sub-1")

        // The call's PostToolUse carries the same input (in any key order).
        let done = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PostToolUse",
            "tool_name": "Bash",
            "tool_input": ["description": "Push", "command": command],
            "tool_response": ["stdout": "ok"],
            "tool_use_id": "toolu_1",
            "agent_id": "sub-1"
        ]))
        XCTAssertEqual(done.name, .postToolUse)
        XCTAssertEqual(done.toolKey, request.toolKey)
        let other = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PostToolUseFailure",
            "tool_name": "Bash",
            "tool_input": ["command": "git push origin main"],
            "error": "Exit code 1"
        ]))
        XCTAssertEqual(other.name, .postToolUse, "a failed call is over too")
        XCTAssertNotEqual(other.toolKey, request.toolKey)
    }

    /// What tells a call still running from one that ended: its id on each
    /// of its events, a refusal by auto mode included.
    func testToolCallEventsCarryTheirToolUseID() throws {
        for (hook, name) in [
            ("PreToolUse", AgentHookEvent.Name.preToolUse), ("PostToolUse", .postToolUse),
            ("PostToolUseFailure", .postToolUse), ("PermissionDenied", .permissionDenied)
        ] {
            let event = try XCTUnwrap(claudeEvent([
                "hook_event_name": hook, "tool_name": "Bash", "tool_input": ["command": "rm -rf build"],
                "tool_use_id": "toolu_01A", "reason": "destructive"
            ]), hook)
            XCTAssertEqual(event.name, name, hook)
            XCTAssertEqual(event.toolUseID, "toolu_01A", hook)
        }
        let request = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "ls"], "tool_use_id": "toolu_01A"
        ]))
        XCTAssertNil(request.toolUseID, "only the call's own events")
    }

    func testAPolledPromptSaysSo() throws {
        let polled = try XCTUnwrap(claudeEvent(["hook_event_name": "UserPromptSubmit", "prompt": "hi", "source": "poll_event"]))
        XCTAssertEqual(polled.source, "poll_event")
        XCTAssertNil(try XCTUnwrap(claudeEvent(["hook_event_name": "UserPromptSubmit", "prompt": "hi"])).source)
    }

    func testPreToolUseCarriesNoInputExcerpt() throws {
        let event = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": ["command": "ls"]
        ]))
        XCTAssertEqual(event.toolName, "Bash")
        XCTAssertNil(event.toolSummary)
        XCTAssertNil(event.toolKey)
    }

    func testFileToolExcerptDropsProjectAndHomePrefixes() {
        let env = self.env.merging(["HOME": "/Users/me"]) { $1 }
        let inProject = claudeEvent([
            "hook_event_name": "PermissionRequest", "cwd": "/Users/me/proj",
            "tool_name": "Edit", "tool_input": ["file_path": "/Users/me/proj/Sources/App.swift"]
        ], env: env)
        XCTAssertEqual(inProject?.toolSummary, "Sources/App.swift")
        let inHome = claudeEvent([
            "hook_event_name": "PermissionRequest", "cwd": "/Users/me/proj",
            "tool_name": "Write", "tool_input": ["file_path": "/Users/me/.zshrc"]
        ], env: env)
        XCTAssertEqual(inHome?.toolSummary, "~/.zshrc")
    }

    func testAskUserQuestionExcerptIsTheQuestion() {
        let event = claudeEvent([
            "hook_event_name": "PermissionRequest",
            "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "Which database?", "header": "DB", "options": []]]]
        ])
        XCTAssertEqual(event?.toolSummary, "Which database?")
    }

    /// A question dialog's request carries what it asks and offers, for
    /// its task's row: every question with its options, cleaned and
    /// bounded, or nothing.
    func testQuestionDialogCarriesItsQuestionsAndOptions() throws {
        let options: [[String: Any]] = [
            ["label": "Staging replica (Recommended)", "description": "Safe to wipe;\nrefreshed every night"],
            ["label": "Local Postgres"],
        ]
        let input: [String: Any] = ["questions": [
            ["question": "Which database should the import job write to?", "header": "DB", "multiSelect": false, "options": options],
            ["question": "And when?", "options": [["label": "Now"], ["label": "Tonight"]]],
        ]]
        func request(_ hook: String = "PermissionRequest", tool: String = "AskUserQuestion") -> AgentHookEvent? {
            claudeEvent(["hook_event_name": hook, "tool_name": tool, "tool_input": input])
        }
        let event = try XCTUnwrap(request())
        let dialog = AgentDialog(questions: [
            .init(text: "Which database should the import job write to?", options: [
                .init(label: "Staging replica (Recommended)", detail: "Safe to wipe; refreshed every night"),
                .init(label: "Local Postgres", detail: nil),
            ]),
            .init(text: "And when?", options: [.init(label: "Now", detail: nil), .init(label: "Tonight", detail: nil)]),
        ])
        XCTAssertEqual(event.dialog, dialog)
        XCTAssertNil(request("PreToolUse")?.dialog, "the dialog's own request alone")
        XCTAssertNil(request("PostToolUse")?.dialog)
        XCTAssertNil(request(tool: "Bash")?.dialog)

        // Through the queue's line, and from one written before the field.
        let line = try JSONEncoder().encode(event)
        XCTAssertEqual(try JSONDecoder().decode(AgentHookEvent.self, from: line).dialog, dialog)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        func read(_ object: [String: Any]) throws -> AgentHookEvent {
            try JSONDecoder().decode(AgentHookEvent.self, from: JSONSerialization.data(withJSONObject: object))
        }
        object["dialog"] = nil
        let older = try read(object)
        XCTAssertNil(older.dialog)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(older), as: UTF8.self).contains("dialog"), "no field without a dialog")
        // A line of another shape (another build's) keeps its event: no
        // dialog to list, the dialog's line all the same.
        let fiveQuestions = (1...5).map { ["text": "Question \($0)?", "options": [] as [Any]] }
        for other in [["questions": [["text": 7]]], ["asks": "?"], "?", ["questions": [] as [Any]], ["questions": fiveQuestions]] as [Any] {
            object["dialog"] = other
            let read = try read(object)
            XCTAssertEqual(read.name, .permissionRequest)
            XCTAssertNil(read.dialog, "\(other)")
        }
        // What it reads is bounded again: the reader can't count on its writer.
        object["dialog"] = ["questions": [["text": String(repeating: "why ", count: 500), "options": (1...9).map { ["label": "Option \($0)"] }]]]
        let unbounded = try read(object).dialog
        XCTAssertEqual(unbounded?.questions.first?.text.count, 300)
        XCTAssertEqual(unbounded?.questions.first?.options, [])

        // Every option of a question, or none: half of them would mislead.
        func parsed(_ listed: [[String: Any]], question: Any = "Which?") -> AgentDialog? {
            AgentDialog(toolInput: ["questions": [["question": question, "options": listed]]])
        }
        XCTAssertEqual(parsed(options + [["description": "no label"]])?.questions.first?.options, [])
        XCTAssertEqual(parsed(options + [["label": " "]])?.questions.first?.options, [], "a label that says nothing")
        XCTAssertEqual(parsed((1...7).map { ["label": "Option \($0)"] })?.questions.first?.options, [])
        XCTAssertEqual(parsed((1...6).map { ["label": "Option \($0)"] })?.questions.first?.options.count, 6)
        // Every question, or no dialog on the row.
        for unshown in [7, " "] as [Any] {
            XCTAssertNil(AgentDialog(toolInput: ["questions": [["question": "Which?"], ["question": unshown]]]), "one of two: \(unshown)")
        }
        XCTAssertNil(AgentDialog(toolInput: ["questions": [] as [Any]]))
        XCTAssertNil(AgentDialog(toolInput: ["questions": (1...5).map { ["question": "Question \($0)?"] }]), "more than the dialog asks")
        XCTAssertEqual(AgentDialog(toolInput: ["questions": (1...4).map { ["question": "Question \($0)?"] }])?.questions.count, 4)
        let long = try XCTUnwrap(parsed([["label": String(repeating: "label ", count: 40), "description": String(repeating: "detail ", count: 60)]]))
        XCTAssertEqual(long.questions.first?.options.first?.label.count, 80)
        XCTAssertEqual(long.questions.first?.options.first?.detail?.count, 160)
        XCTAssertEqual(parsed([], question: String(repeating: "why ", count: 200))?.questions.first?.text.count, 300)
    }

    func testLongInputIsBoundedAndNeverStored() throws {
        let content = String(repeating: "secret ", count: 50_000)
        let event = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PermissionRequest",
            "tool_name": "Bash",
            "tool_input": ["command": content]
        ]))
        XCTAssertLessThanOrEqual(try XCTUnwrap(event.toolSummary).count, AgentToolInput.maxSummaryLength)
        XCTAssertTrue(try XCTUnwrap(event.toolSummary).hasSuffix("…"))
        let line = try JSONEncoder().encode(event)
        XCTAssertLessThan(line.count, 1_000, "the queue line holds an excerpt, not the input")
    }

    /// Two Greps for one pattern in different places are different calls:
    /// one finishing must not clear the other's dialog.
    func testCallKeyReadsTheWholeInput() {
        let etc = AgentToolInput.key(toolName: "Grep", input: ["pattern": "TODO", "path": "/etc"])
        let src = AgentToolInput.key(toolName: "Grep", input: ["pattern": "TODO", "path": "./src"])
        XCTAssertNotEqual(etc, src)
        // Answering rewrites these inputs: the question, or the name alone.
        let asked = AgentToolInput.key(toolName: "AskUserQuestion", input: ["questions": [["question": "DB?"]]])
        let answered = AgentToolInput.key(
            toolName: "AskUserQuestion", input: ["questions": [["question": "DB?"]], "answers": ["DB?": "Postgres"]]
        )
        XCTAssertEqual(asked, answered)
        XCTAssertEqual(
            AgentToolInput.key(toolName: "ExitPlanMode", input: ["plan": "v1"]),
            AgentToolInput.key(toolName: "ExitPlanMode", input: ["plan": "v2, edited"])
        )
    }

    /// Runs inside a sync hook: a long command followed by a sea of
    /// whitespace must not cost a recount per scalar.
    func testCleanIsLinearOnHugeWhitespace() {
        let input = String(repeating: "x", count: 600) + String(repeating: " ", count: 500_000) + "y"
        let start = Date()
        XCTAssertEqual(AgentText.clean(input, maxLength: 160), String(repeating: "x", count: 159) + "…")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testMCPToolKeyIgnoresKeyOrder() {
        let first = AgentToolInput.key(toolName: "mcp__github__create_issue", input: ["title": "A", "body": "B"])
        let second = AgentToolInput.key(toolName: "mcp__github__create_issue", input: ["body": "B", "title": "A"])
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, AgentToolInput.key(toolName: "mcp__github__create_issue", input: ["title": "C"]))
        XCTAssertNil(AgentToolInput.summary(toolName: "mcp__github__create_issue", input: ["title": "A"], cwd: nil, home: nil))
    }

    func testNotificationTypeAndCleanMessage() {
        let event = claudeEvent([
            "hook_event_name": "Notification",
            "notification_type": "permission_prompt",
            "message": "Claude needs\n\tyour permission\u{07}"
        ])
        XCTAssertEqual(event?.notificationType, "permission_prompt")
        XCTAssertEqual(event?.detail, "Claude needs your permission")
    }

    func testSubagentStopCarriesItsAgentID() {
        let event = claudeEvent(["hook_event_name": "SubagentStop", "agent_id": "sub-9", "agent_type": "Explore"])
        XCTAssertEqual(event?.name, .subagentStop)
        XCTAssertEqual(event?.agentID, "sub-9")
        XCTAssertNil(claudeEvent(["hook_event_name": "Stop", "agent_id": ""])?.agentID)
    }

    func testDetailedEventRoundTripsThroughJSONLine() throws {
        let event = try XCTUnwrap(claudeEvent([
            "hook_event_name": "PermissionRequest",
            "tool_name": "WebFetch",
            "tool_input": ["url": "https://example.com"],
            "agent_id": "sub-1"
        ]))
        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(decoded, event)
        XCTAssertEqual(decoded.toolSummary, "https://example.com")
    }

    func testTurnLevelClaudeEventsCarryTheirTranscriptPath() throws {
        let path = "/Users/me/.claude/projects/-tmp-proj/5f0c8a52.jsonl"
        for hookName in ["SessionStart", "UserPromptSubmit", "Stop"] {
            XCTAssertEqual(claudeEvent(["hook_event_name": hookName, "transcript_path": path])?.transcriptPath, path, hookName)
        }
        for hookName in ["PreToolUse", "PostToolUse", "Notification", "SessionEnd", "SubagentStop"] {
            XCTAssertNil(claudeEvent(["hook_event_name": hookName, "transcript_path": path])?.transcriptPath, hookName)
        }
        for invalid in ["relative/session.jsonl", "/tmp/session.json", "/etc/passwd\u{0}.jsonl", ""] {
            XCTAssertNil(claudeEvent(["hook_event_name": "Stop", "transcript_path": invalid])?.transcriptPath, invalid)
        }
        XCTAssertNil(claudeEvent(["hook_event_name": "Stop", "transcript_path": 42])?.transcriptPath)

        let event = try XCTUnwrap(claudeEvent(["hook_event_name": "SessionStart", "transcript_path": path]))
        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(decoded.transcriptPath, path)
        // Lines queued by older builds have no transcript path.
        let legacy = try JSONDecoder().decode(
            AgentHookEvent.self,
            from: Data(#"{"kind":"claude","name":"stop","sessionID":"s","timestamp":1}"#.utf8)
        )
        XCTAssertNil(legacy.transcriptPath)
    }

    /// `claude -p` answers PermissionRequest itself (a denial) — no dialog.
    func testHeadlessClaudeDetection() {
        let instance = ProcessInstance(pid: 1, startedAt: 1)
        let headless = ForegroundProcess(instance: instance, name: "claude", arguments: ["claude", "-p", "fix it"])
        let print = ForegroundProcess(instance: instance, name: "claude", arguments: ["claude", "--print"])
        let interactive = ForegroundProcess(instance: instance, name: "claude", arguments: ["claude", "--resume", "x"])
        let codex = ForegroundProcess(instance: instance, name: "codex", arguments: ["codex", "-p", "profile"])
        XCTAssertEqual(headless.headlessAgent, .claude)
        XCTAssertEqual(print.headlessAgent, .claude)
        XCTAssertEqual(interactive.interactiveAgent, .claude)
        XCTAssertEqual(codex.interactiveAgent, .codex)
    }

    // MARK: - AgentText

    func testCleanStripsControlAndInvisibleFormatting() {
        XCTAssertEqual(AgentText.clean("a\u{1B}]0;title\u{07}b", maxLength: 50), "a]0;titleb")
        XCTAssertEqual(AgentText.clean("safe\u{202E}txt.exe\u{200B}", maxLength: 50), "safetxt.exe")
        XCTAssertEqual(AgentText.clean("  line one\r\n\n line\u{2028}two  ", maxLength: 50), "line one line two")
        XCTAssertEqual(AgentText.clean("👩\u{200D}💻 ok", maxLength: 50), "👩\u{200D}💻 ok", "ZWJ sequences survive")
        XCTAssertNil(AgentText.clean("\u{1B}\u{07} \n", maxLength: 50))
        XCTAssertNil(AgentText.clean("text", maxLength: 0))
    }

    func testCleanTruncatesWithEllipsis() {
        XCTAssertEqual(AgentText.clean("abcdef", maxLength: 6), "abcdef")
        XCTAssertEqual(AgentText.clean("abcdefg", maxLength: 6), "abcde…")
        XCTAssertEqual(AgentText.clean(String(repeating: "x", count: 100_000), maxLength: 10)?.count, 10)
    }

    func testCodexTurnComplete() {
        let emitter = ProcessInstance(pid: 321, startedAt: 4)
        let payload: [String: Any] = [
            "type": "agent-turn-complete",
            "thread-id": "thread-9",
            "cwd": "/tmp/proj",
            "input-messages": ["Start the task.", "Go on."],
            "last-assistant-message": "Done."
        ]
        let event = AgentHookEvent(
            kind: .codex,
            payload: payload,
            env: env,
            now: 5,
            emitterProcess: emitter
        )
        XCTAssertEqual(event?.name, .turnComplete)
        XCTAssertEqual(event?.sessionID, "thread-9")
        XCTAssertNil(event?.soleInputDigest, "a later turn or a fork holds more than one message")
        XCTAssertEqual(event?.lastInputDigest, CodexLaunch.promptDigest("Go on."))
        var told = payload
        told["input-messages"] = ["Start the task.", MissionPromptText.prefix + " Done."]
        XCTAssertNil(AgentHookEvent(kind: .codex, payload: told, env: env, now: 5)?.lastInputDigest, "Nirux wrote it")
        var first = payload
        first["input-messages"] = ["Start the task."]
        XCTAssertEqual(AgentHookEvent(kind: .codex, payload: first, env: env, now: 5)?.soleInputDigest,
                       CodexLaunch.promptDigest("Start the task."), "its only message, never the text")
        XCTAssertEqual(event?.detail, "Done.")
        XCTAssertEqual(event?.emitterProcess, emitter)
    }

    func testCodexLongMessageTruncated() {
        let payload: [String: Any] = [
            "type": "agent-turn-complete",
            "last-assistant-message": String(repeating: "x", count: 1000)
        ]
        let event = AgentHookEvent(kind: .codex, payload: payload, env: env, now: 5)
        XCTAssertEqual(event?.detail?.count, 500)
    }

    func testCodexUnknownTypeIgnored() {
        let payload: [String: Any] = ["type": "something-else"]
        XCTAssertNil(AgentHookEvent(kind: .codex, payload: payload, env: env, now: 1))
    }

    func testEventRoundTripsThroughJSONLine() throws {
        let payload: [String: Any] = [
            "hook_event_name": "Stop", "session_id": "s1", "cwd": "/p"
        ]
        let event = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: payload, env: env, now: 42))
        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: data)
        XCTAssertEqual(event, decoded)
    }

    func testCodexEmitterRoundTripsThroughJSONLine() throws {
        let payload: [String: Any] = [
            "type": "agent-turn-complete", "thread-id": "thread-9"
        ]
        let event = try XCTUnwrap(AgentHookEvent(
            kind: .codex,
            payload: payload,
            env: env,
            now: 42,
            emitterProcess: ProcessInstance(pid: 321, startedAt: 40)
        ))

        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: data)

        XCTAssertEqual(event, decoded)
    }

    func testClaudeSessionStartSourceCaptured() {
        let start: [String: Any] = [
            "hook_event_name": "SessionStart", "session_id": "s", "source": "compact"
        ]
        let stop: [String: Any] = [
            "hook_event_name": "Stop", "session_id": "s", "source": "compact"
        ]
        XCTAssertEqual(AgentHookEvent(kind: .claude, payload: start, env: env, now: 1)?.source, "compact")
        XCTAssertNil(AgentHookEvent(kind: .claude, payload: stop, env: env, now: 1)?.source)
    }

    func testClaudeEmitterAndSourceRoundTripThroughJSONLine() throws {
        let payload: [String: Any] = [
            "hook_event_name": "SessionStart", "session_id": "s1", "source": "resume"
        ]
        let event = try XCTUnwrap(AgentHookEvent(
            kind: .claude,
            payload: payload,
            env: env,
            now: 42,
            // Admission compares this exactly after the JSON round trip.
            emitterProcess: ProcessInstance(pid: 7302, startedAt: 1_790_454_481.825692)
        ))

        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: JSONEncoder().encode(event))

        XCTAssertEqual(event, decoded)
    }

    func testLegacyClaudeEventDecodesWithoutSourceOrEmitter() throws {
        let data = Data(#"{"kind":"claude","name":"sessionStart","sessionID":"s","timestamp":42}"#.utf8)

        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: data)

        XCTAssertEqual(decoded.sessionID, "s")
        XCTAssertNil(decoded.source)
        XCTAssertNil(decoded.emitterProcess)
    }

    func testLegacyCodexEventDecodesWithoutEmitter() throws {
        let data = Data(#"{"kind":"codex","name":"turnComplete","timestamp":42}"#.utf8)

        let decoded = try JSONDecoder().decode(AgentHookEvent.self, from: data)

        XCTAssertNil(decoded.emitterProcess)
    }

    /// A receiver that holds the queue's lock checked its name and is about
    /// to write: the drain leaves the queue to it, and says so
    /// (`QueueFile`). One that keeps it (stopped mid-write) loses it a few
    /// seconds of drains later.
    @MainActor
    func testTheDrainLeavesTheQueueToAReceiverHoldingIt() throws {
        try inScratchStateDirectory {
            let url = AgentHookCenter.eventsURL
            XCTAssertNil(QueueFile.append(Data("{}\n".utf8), to: url))
            let receiver = open(url.path, O_RDONLY)
            defer { close(receiver) }
            XCTAssertEqual(flock(receiver, LOCK_EX), 0)
            let center = AgentHookCenter()
            for _ in 0..<QueueFile.busyDrainsBeforeTaking { XCTAssertFalse(center.drain()) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertTrue(center.drain())
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    /// A run stopped between setting the queue aside and reading it: the
    /// next launch applies those hooks once, before newer ones, each file
    /// deleted before its lines apply.
    @MainActor
    func testADrainAppliesWhatAStoppedRunSetAsideFirst() throws {
        try inScratchStateDirectory {
            try queueHook(of: "set aside 1")
            try queueHook(of: "set aside 2")
            try FileManager.default.moveItem(at: AgentHookCenter.eventsURL, to: hooksAside)
            try queueHook(of: "newer")
            let center = AgentHookCenter()
            var routed: [String] = []
            center.resolver = { [hooksAside] agentUUID in
                XCTAssertFalse(FileManager.default.fileExists(atPath: hooksAside.path), agentUUID)
                routed.append(agentUUID)
                return nil
            }
            XCTAssertTrue(center.drain())
            XCTAssertEqual(routed, ["set aside 1", "set aside 2", "newer"])
            XCTAssertTrue(center.drain())
            XCTAssertEqual(routed.count, 3, "applied once")
        }
    }

    /// What a stopped run set aside applies even while a receiver holds
    /// the queue; the drain says the queue's hooks still wait.
    @MainActor
    func testWhatAStoppedRunSetAsideAppliesWhileAReceiverHoldsTheQueue() throws {
        try inScratchStateDirectory {
            try queueHook(of: "set aside")
            try FileManager.default.moveItem(at: AgentHookCenter.eventsURL, to: hooksAside)
            try queueHook(of: "held")
            let receiver = open(AgentHookCenter.eventsURL.path, O_RDONLY)
            defer { close(receiver) }
            XCTAssertEqual(flock(receiver, LOCK_EX), 0)
            let column = ColumnState(waitingTask: WaitingTaskView())
            let workspace = WorkspaceState(cwd: NSTemporaryDirectory(), firstColumn: column)
            let center = AgentHookCenter()
            center.resolver = { _ in
                AgentHookCenter.Resolution(
                    workspace: workspace, column: column, columnIndex: 0, isUserFocused: false, approvalHold: .never
                )
            }
            var applied: [[String?]] = []
            center.onEventsApplied = { applied.append($0.map(\.event.agentUUID)) }
            XCTAssertFalse(center.drain())
            XCTAssertEqual(applied, [["set aside"]])
            XCTAssertEqual(flock(receiver, LOCK_UN), 0)
            XCTAssertTrue(center.drain())
            XCTAssertEqual(applied, [["set aside"], ["held"]])
        }
    }

    /// A file set aside that Nirux can't delete waits unapplied, and the
    /// drain says so; it applies once it can be deleted.
    @MainActor
    func testAFileSetAsideThatCantBeDeletedWaitsUnapplied() throws {
        try inScratchStateDirectory {
            try queueHook(of: "set aside")
            try FileManager.default.moveItem(at: AgentHookCenter.eventsURL, to: hooksAside)
            let center = AgentHookCenter()
            var routed: [String] = []
            center.resolver = { routed.append($0); return nil }
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: hooksAside.path)
            let undeletable = center.drain()
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: hooksAside.path)
            XCTAssertFalse(undeletable)
            XCTAssertEqual(routed, [])
            XCTAssertTrue(center.drain())
            XCTAssertEqual(routed, ["set aside"])
        }
    }

    /// A file set aside that Nirux can't read is kept, not lost, and the
    /// drain says so; it applies once it can be read.
    @MainActor
    func testAFileSetAsideThatCantBeReadIsKept() throws {
        try inScratchStateDirectory {
            try queueHook(of: "set aside")
            try FileManager.default.moveItem(at: AgentHookCenter.eventsURL, to: hooksAside)
            let center = AgentHookCenter()
            var routed: [String] = []
            center.resolver = { routed.append($0); return nil }
            XCTAssertEqual(chmod(hooksAside.path, 0), 0)
            let unreadable = center.drain()
            XCTAssertEqual(chmod(hooksAside.path, 0o600), 0)
            XCTAssertFalse(unreadable)
            XCTAssertEqual(routed, [])
            XCTAssertTrue(center.drain())
            XCTAssertEqual(routed, ["set aside"])
        }
    }

    /// Where a drain sets the hook queue aside.
    private var hooksAside: URL {
        AgentHookCenter.eventsURL.deletingPathExtension().appendingPathExtension("processing")
    }

    /// Queues a Stop hook from the agent `agentUUID`, as its receiver does.
    private func queueHook(of agentUUID: String) throws {
        var line = try JSONEncoder().encode(AgentHookEvent(kind: .claude, name: .stop, agentUUID: agentUUID))
        line.append(0x0A)
        XCTAssertNil(QueueFile.append(line, to: AgentHookCenter.eventsURL))
    }

    /// Runs `body` with the state directory, where the hook queue is, in a
    /// fresh temporary folder.
    @MainActor
    private func inScratchStateDirectory(_ body: () throws -> Void) throws {
        let state = try temporaryFolder("nirux-hook-queue")
        useStateFolder(state.path)
        try body()
    }

    func testReceiverOnlyAcceptsNiruxTerminals() {
        XCTAssertTrue(AgentHookCLI.isFromNiruxTerminal(env: env))
        XCTAssertFalse(AgentHookCLI.isFromNiruxTerminal(env: [:]), "agent outside Nirux")
        XCTAssertFalse(AgentHookCLI.isFromNiruxTerminal(env: ["NIRUX_AGENT_UUID": ""]))
        XCTAssertFalse(
            AgentHookCLI.isFromNiruxTerminal(env: ["NIRUX_WORKSPACE_ID": "ws-1"]),
            "the column UUID is what routes an event"
        )
    }
}
