import CryptoKit
import Foundation

/// Filesystem mailbox CLI used by both sides of a Mission. Commands append
/// events to the app-owned queue; wait commands only read the atomically
/// written mission ledger, so no CLI process races the app for state writes.
///
/// A Claude Code child's `ask` returns at once: Nirux types the answer into
/// its prompt (see `MissionStore.pendingPromptDeliveries`). A Codex child's
/// waits for it, since Codex reports no dialogs and Nirux can't tell that
/// its prompt is free.
///
/// Exit statuses, as the installed skill and the child's startup prompt
/// explain them to agents: 0 done, 1 Nirux state could not be read or
/// written, 2 invalid usage, 3 nothing yet (run the same command again),
/// 4 stop (handoffs off, Mission over, not this terminal's to answer, or
/// nothing to accept).
enum MissionEventCLI {
    static let maxMessageLength = 500
    /// A question's `--recommend`, on one line, in characters and in
    /// scalars: the question's id typed after it must fit what Nirux types.
    static let maxRecommendationLength = 300
    static let maxRecommendationScalars = 600

    /// How a child asks, as its instructions show it.
    static let askCommand = "\"$NIRUX_CLI_PATH\" --mission ask --kind \"<kind>\" --message \"...\" --recommend \"...\""
    /// What the kinds mean and what to recommend, as a child's instructions say it.
    static let askGuide = "Kinds: decision (a choice the task leaves open), access (something only a person can give: "
        + "a login, a secret, a permission), spec-mismatch (the task contradicts the code or itself). For a decision or a "
        + "spec mismatch, recommend the answer you'd pick; for access, say exactly what is needed and where."
    /// A parent's message to its child (`tell`, `reply`): typed into the
    /// child's prompt as the agent reads it, so it may be longer.
    static let maxInstructionLength = 4_000

    /// The longest message of an event of `kind`.
    static func maxLength(of kind: MissionEvent.Kind) -> Int {
        [.instruction, .response].contains(kind) ? maxInstructionLength : maxMessageLength
    }

    /// The most of a message Nirux types whole, in scalars: what it types
    /// holds `TypedPromptSanitizer.maxCharacters`, a header included.
    /// Emoji and combining marks take several.
    static let maxScalars = TypedPromptSanitizer.maxCharacters - MissionPromptText.headerScalars

    /// Why `message`, trimmed, can't be sent within `limit` characters; nil
    /// when it can.
    static func problem(with message: String, limit: Int) -> String? {
        guard !message.isEmpty, message.count <= limit else { return "message must hold 1 to \(limit) characters." }
        let scalars = message.unicodeScalars.count
        guard scalars <= maxScalars else {
            return "message holds \(scalars) Unicode scalars, past the \(maxScalars) Nirux types whole "
                + "(an emoji or an accent can take several): shorten it."
        }
        return nil
    }

    static func fits(_ message: String, limit: Int) -> Bool {
        problem(with: message, limit: limit) == nil
    }

    /// `--recommend` on one line, whitespace folded, then quoted as the
    /// parent reads it (`MissionPromptText.quoted`), so what it accepts is
    /// what it saw; nil when it doesn't fit. A huge one is cut past twice the
    /// limit, so a cut one is still refused.
    static func recommendation(_ raw: String) -> String? {
        AgentText.clean(raw, maxLength: maxRecommendationLength * 2).map(MissionPromptText.quoted).flatMap {
            fits($0, limit: maxRecommendationLength) && $0.unicodeScalars.count <= maxRecommendationScalars ? $0 : nil
        }
    }

    /// Why a reply can't accept `question`'s recommendation; `field` names
    /// what to write the answer with instead, `handOver` how to leave an
    /// access question to the user.
    static func nothingToAccept(_ question: MissionEvent, field: String, handOver: String) -> String {
        if question.questionKind == .access {
            return "An access question has no answer to accept: only the user can give what it needs, so \(handOver), "
                + "unless you can say what to do instead with \(field)."
        }
        if let kind = question.questionKind, question.recommendation != nil {
            return "This build of Nirux can't accept the recommendation of a “\(MissionPromptText.quoted(kind.rawValue))” "
                + "question: write your answer with \(field)."
        }
        return "That question has no recommended answer: write yours with \(field)."
    }
    /// Agent shell tools stop foreground commands after a few minutes (two
    /// by default in Claude Code), so a wait never lasts longer than this and
    /// the agent runs the same command again to keep waiting.
    static let defaultWaitTimeout: TimeInterval = 90
    /// Upper bound of the wait-loop backoff while the ledger is unchanged.
    static let maxPollInterval: TimeInterval = 1
    /// How long an identical `ask` still prints an answer the child already
    /// received, and an identical `tell` counts as the message already
    /// typed, so rerunning a command whose output the shell tool cut short
    /// is harmless. After that, the same text is a new question or message.
    static let answerReplayWindow: TimeInterval = 60
    /// How long Nirux keeps a `tell` to type at the child's next free
    /// prompt (a turn may run long). Past it, Nirux gives it up and tells
    /// its sender.
    static let instructionLifetime: TimeInterval = 24 * 3600
    /// What a `tell` an older build recorded had (see
    /// `MissionEvent.typableUntil`).
    static let olderInstructionLifetime: TimeInterval = 3600
    /// A `tell` still untyped this long after it was sent: its sender hears
    /// what holds it, once.
    static let instructionHeldNotice: TimeInterval = 3600
    /// How long Nirux keeps trying to type a child's question or completion
    /// into its parent's prompt. A question then waits on the user alone.
    static let parentMessageLifetime: TimeInterval = 3600

    private struct ChildContext {
        let missionID: String
        let workspaceID: String
        let agentUUID: String
    }

    private struct ParentContext {
        let workspaceID: String
        let agentUUID: String
    }

    private struct InboxMessage: Encodable {
        let eventID: String
        let missionID: String
        let kind: String
        let branch: String
        let message: String
        let questionKind: String?
        let recommendation: String?
        /// True when `reply --accept` may send the recommendation.
        let acceptsRecommendation: Bool?
    }

    /// Entry point for `Nirux --mission <command> [options]`.
    static func main(
        _ arguments: [String],
        handoffsEnabled: () -> Bool? = {
            Persistence.load().map { PersistedSettings.effective($0.settings).missionHandoffsEnabled }
        },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        missionsURL: URL = MissionStore.defaultFileURL
    ) -> Int32 {
        let commands = "ask|completed|receive|reply|tell [options]"
        guard let command = arguments.first else { return usage(commands) }
        // Terminals keep their Mission environment after the setting is
        // turned off, while Nirux drops their events: say so, don't wait.
        // A space's Lead and its tasks, and the sub-tasks a task's agent
        // started with its tools, keep their Missions.
        guard handoffsEnabled() != false || isAlwaysCarried(environment: environment, missionsURL: missionsURL) else {
            writeStandardError("Mission handoffs are turned off in Nirux Settings; stop using Mission commands.")
            return 4
        }
        let options = Array(arguments.dropFirst())
        switch command {
        case "ask": return ask(arguments: options, environment: environment, missionsURL: missionsURL)
        case "receive": return receive(arguments: options, environment: environment, missionsURL: missionsURL)
        case "reply": return reply(arguments: options, environment: environment, missionsURL: missionsURL)
        case "tell": return tell(arguments: options, environment: environment, missionsURL: missionsURL)
        case MissionEvent.Kind.question.rawValue:
            return run(kind: .question, arguments: options, environment: environment, missionsURL: missionsURL)
        case MissionEvent.Kind.completed.rawValue:
            return run(kind: .completed, arguments: options, environment: environment, missionsURL: missionsURL)
        default: return usage(commands)
        }
    }

    /// A space's Lead (`NIRUX_LEAD=1`), or the child of a Mission Nirux
    /// always carries (`Mission.isAlwaysCarried`: a Lead's task, or a
    /// sub-task a task's agent started with its tools): Nirux carries their
    /// Missions whatever the setting.
    static func isAlwaysCarried(environment: [String: String], missionsURL: URL) -> Bool {
        if environment[LeadChannel.environmentKey] == "1" { return true }
        guard let missionID = environment["NIRUX_MISSION_ID"] else { return false }
        var ledger = MissionLedgerReader(url: missionsURL)
        ledger.refresh()
        return ledger.missions.first { $0.id == missionID }?.isAlwaysCarried == true
    }

    static func run(
        kind: MissionEvent.Kind,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        eventsURL: URL = MissionEventCenter.defaultEventsURL,
        missionsURL: URL = MissionStore.defaultFileURL,
        claimedLetters: () -> Set<String> = MissionWaitHook.claimedLetters
    ) -> Int32 {
        guard kind == .question || kind == .completed else { return usage("completed --message <text>") }
        guard let context = childContext(environment) else { return notAMissionTerminal(child: true) }
        let options = parseOptions(arguments, allowed: ["--message"])
        guard let options,
              let message = validMessage(options["--message"])
        else { return usage("\(kind.rawValue) \(messageUsage(options?["--message"]))") }

        // An unreadable ledger still queues the event, as before: Nirux
        // validates it again when draining the queue.
        var ledger = MissionLedgerReader(url: missionsURL)
        if ledger.refresh(), case let .unavailable(problem) = childMission(context, in: ledger.missions, claimed: claimedLetters) {
            writeStandardError(problem)
            return 4
        }
        let event = MissionEvent(
            id: UUID().uuidString,
            missionID: context.missionID,
            childWorkspaceID: context.workspaceID,
            childAgentUUID: context.agentUUID,
            kind: kind,
            message: message,
            timestamp: now
        )
        return append(event, to: eventsURL) ? 0 : 1
    }

    /// Emit a correlated question. A Claude Code child returns at once and
    /// ends its turn: Nirux types the answer into its prompt. Any other
    /// child waits until a response is persisted, and running the same
    /// command again after a timeout resumes the same question. Either way
    /// an identical `ask` prints an answer that already came.
    static func ask(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: () -> TimeInterval = { Date().timeIntervalSince1970 },
        eventsURL: URL = MissionEventCenter.defaultEventsURL,
        missionsURL: URL = MissionStore.defaultFileURL,
        pollInterval: TimeInterval = 0.2,
        confirmationTimeout: TimeInterval = 5,
        workspaceTitle: (String) -> String? = savedWorkspaceTitle,
        output: (String) -> Void = writeStandardOutput,
        notice: (String) -> Void = writeStandardError,
        claimedLetters: () -> Set<String> = MissionWaitHook.claimedLetters
    ) -> Int32 {
        guard let context = childContext(environment) else { return notAMissionTerminal(child: true) }
        let options = parseOptions(arguments, allowed: ["--message", "--kind", "--recommend", "--timeout"])
        guard let options,
              let message = validMessage(options["--message"]),
              let kind = optional(options["--kind"], { raw in MissionEvent.QuestionKind.known.first { $0.rawValue == raw } }),
              let recommendation = optional(options["--recommend"], recommendation),
              let timeout = validTimeout(options["--timeout"])
        else {
            let kinds = MissionEvent.QuestionKind.known.map(\.rawValue).joined(separator: "|")
            return usage(
                "ask \(messageUsage(options?["--message"])) [--kind \(kinds)] "
                    + "[--recommend <1-\(maxRecommendationLength) characters, one line>] [--timeout <seconds>]"
            )
        }

        var ledger = MissionLedgerReader(url: missionsURL)
        guard loadLedger(&ledger) else { return unreadableLedger(missionsURL) }
        let mission: Mission
        switch childMission(context, in: ledger.missions, claimed: claimedLetters) {
        case let .active(active):
            mission = active
        case let .unavailable(problem):
            writeStandardError(problem)
            return 4
        }
        let questionID = questionID(for: message, context: context, in: mission, now: now())
        let typesAnswer = mission.childAgent == .claude
        if let recorded = mission.events.first(where: { $0.id == questionID }), kind != nil || recommendation != nil,
           recorded.questionKind != kind || recorded.recommendation != recommendation {
            notice("This question was recorded earlier with another kind or recommendation, which stand: "
                + "ask in other words to change them.")
        }
        if !mission.events.contains(where: { $0.id == questionID }) {
            var question = MissionEvent(
                id: questionID,
                missionID: context.missionID,
                childWorkspaceID: context.workspaceID,
                childAgentUUID: context.agentUUID,
                kind: .question,
                message: message,
                timestamp: now()
            )
            question.questionKind = kind
            question.recommendation = recommendation
            guard append(question, to: eventsURL) else { return 1 }
        }

        // A Claude Code child waits only until Nirux recorded the question,
        // like `reply`: ending its turn on a question nobody has would
        // leave it idle for good.
        let outcome = waitForLedger(
            &ledger, timeout: typesAnswer ? confirmationTimeout : timeout, pollInterval: pollInterval
        ) { missions -> AskOutcome? in
            guard let mission = missions.first(where: { $0.id == context.missionID }) else {
                return nil
            }
            if let response = mission.events.first(where: {
                $0.kind == .response && $0.inReplyTo == questionID
            }) {
                return .answered(response)
            }
            guard mission.takesReports(claimed: claimedLetters) else { return .missionCompleted }
            guard let question = mission.events.first(where: { $0.id == questionID }) else { return nil }
            if question.retiredAt != nil { return .retired }
            return typesAnswer ? .recorded : nil
        }
        switch outcome {
        case let .answered(response):
            output(response.message + (response.acceptedRecommendation == true ? "\n" + MissionPromptText.acceptedNote : ""))
            // The answer is printed either way; a lost receipt only means a
            // later identical `ask` prints it once more and queues another.
            _ = append(receipt(for: response, at: now()), to: eventsURL)
            return 0
        case .missionCompleted:
            writeStandardError("This Mission completed before the question was answered.")
            return 4
        case .retired:
            notice("This question was retired. Continue with the new prompt without retrying this ask.")
            return 5
        case .recorded:
            let parent = workspaceTitle(mission.parentWorkspaceID).map { "\"\($0)\"" } ?? "the parent agent"
            output("Question sent to \(parent). End your turn now: Nirux will type the answer into your prompt.")
            return 0
        case nil where typesAnswer:
            writeStandardError(
                "Nirux has not recorded the question yet. Run the exact same command again; it does not ask twice."
            )
            return 3
        case nil:
            writeStandardError(
                "No answer yet; the question stays queued for the parent agent, or the user in Nirux. "
                    + "Run the exact same command again to keep waiting."
            )
            return 3
        }
    }

    /// The title Nirux last saved for a workspace, to name the parent.
    static func savedWorkspaceTitle(_ workspaceID: String) -> String? {
        Persistence.load()?.workspaces.first { $0.id == workspaceID }?.title
    }

    private enum AskOutcome {
        case answered(MissionEvent)
        case missionCompleted
        case retired
        /// Nirux has the question; it types the answer into the prompt.
        case recorded
    }

    private enum ChildMission {
        case active(Mission)
        case unavailable(String)
    }

    /// The Mission this child terminal may ask or report to, or why not.
    private static func childMission(_ context: ChildContext, in missions: [Mission], claimed: () -> Set<String>) -> ChildMission {
        guard let mission = missions.first(where: { $0.id == context.missionID }) else {
            return .unavailable("Nirux has no record of this Mission.")
        }
        // Every column of the child workspace sees the Mission ID, but Nirux
        // only accepts events from the agent it launched for the Mission.
        guard mission.childWorkspaceID == context.workspaceID,
              mission.childAgentUUID == context.agentUUID
        else {
            return .unavailable(
                "Only the agent Nirux launched for this Mission can ask or report; this terminal is another one."
            )
        }
        guard mission.takesReports(claimed: claimed) else {
            return .unavailable("This Mission has already completed.")
        }
        return .active(mission)
    }

    /// Identical questions share a derived ID, so a retry after a shell-tool
    /// timeout never queues a duplicate. An answer the child received more
    /// than `answerReplayWindow` ago moves the same text to a new ID. The
    /// message alone names it: a retry that rewords its kind or
    /// recommendation is still the question first recorded.
    private static func questionID(
        for message: String, context: ChildContext, in mission: Mission, now: TimeInterval
    ) -> String {
        func derivedID(_ generation: Int) -> String {
            derivedEventID([
                "nirux.mission.question",
                context.missionID,
                context.workspaceID,
                context.agentUUID,
                String(generation),
                message
            ])
        }
        let recorded = Set(mission.events.lazy.filter { $0.kind == .question }.map(\.id))
        let answered = Set(mission.events.compactMap { $0.kind == .response ? $0.inReplyTo : nil })
        var settled = Set(mission.events.compactMap { event -> String? in
            guard event.kind == .response,
                  let receivedAt = event.childConsumedAt,
                  now - receivedAt >= answerReplayWindow
            else { return nil }
            return event.inReplyTo
        })
        // A question the child's `completed` retired unanswered: asked again
        // after a `tell` reopened the Mission, it is a new question.
        settled.formUnion(mission.events.lazy
            .filter { $0.kind == .question && $0.parentConsumedAt != nil && !answered.contains($0.id) }
            .map(\.id))
        // A later generation also closes an earlier one, so a clock moved
        // back never reopens an old question and replays its answer.
        var current = derivedID(0)
        var generation = 0
        while recorded.contains(current) {
            let next = derivedID(generation + 1)
            guard settled.contains(current) || recorded.contains(next) else { break }
            current = next
            generation += 1
        }
        return current
    }

    /// RFC 9562 version 8 UUID from a SHA-256 digest. Only the last
    /// component may contain newlines, so the joined input is unambiguous.
    private static func derivedEventID(_ components: [String]) -> String {
        var bytes = Array(SHA256.hash(data: Data(components.joined(separator: "\n").utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return (NSUUID(uuidBytes: bytes) as UUID).uuidString
    }

    /// Child acknowledgement that its agent received this response.
    private static func receipt(for response: MissionEvent, at timestamp: TimeInterval) -> MissionEvent {
        MissionEvent(
            id: UUID().uuidString,
            missionID: response.missionID,
            childWorkspaceID: response.childWorkspaceID,
            childAgentUUID: response.childAgentUUID,
            kind: .acknowledged,
            message: "acknowledged",
            inReplyTo: response.id,
            timestamp: timestamp
        )
    }

    /// Wait for the next unconsumed child question/completion belonging to
    /// this parent column. Questions stay pending until a response is sent;
    /// completion is acknowledged immediately after it is printed.
    static func receive(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        eventsURL: URL = MissionEventCenter.defaultEventsURL,
        missionsURL: URL = MissionStore.defaultFileURL,
        pollInterval: TimeInterval = 0.2,
        output: (String) -> Void = writeStandardOutput
    ) -> Int32 {
        guard let context = parentContext(environment) else { return notAMissionTerminal(child: false) }
        guard let options = parseOptions(arguments, allowed: ["--timeout"]),
              let timeout = validTimeout(options["--timeout"])
        else { return usage("receive [--timeout <seconds>]") }

        var ledger = MissionLedgerReader(url: missionsURL)
        ledger.refresh()
        let next = waitForLedger(&ledger, timeout: timeout, pollInterval: pollInterval) { missions in
            nextParentEvent(context: context, in: missions)
        }
        guard let (mission, event) = next else {
            if !ledger.hasRead, !ledger.isMissing { return unreadableLedger(missionsURL) }
            // A parent that never had a Mission keeps waiting: Nirux records
            // one only after creating its worktree, which can take a while.
            // A Lead's tells to a task not its own keep nothing waiting.
            let missions = ledger.missions.filter {
                $0.parentWorkspaceID == context.workspaceID && $0.parentAgentUUID == context.agentUUID && $0.oneWay != true
            }
            // A `tell` Nirux may still type can reopen its Mission.
            let receivedAt = now()
            if !missions.isEmpty, !missions.contains(where: { mission in
                mission.status == .active || mission.events.contains {
                    $0.kind == .instruction && $0.childConsumedAt == nil && $0.expiredAt == nil
                        && receivedAt < $0.instructionDeadline
                }
            }) {
                writeStandardError("No active Mission for this terminal; stop waiting.")
                return 4
            }
            writeStandardError("No Mission event yet. Run the same command again to keep waiting.")
            return 3
        }
        let message = InboxMessage(
            eventID: event.id,
            missionID: mission.id,
            kind: event.kind.rawValue,
            branch: mission.branch,
            message: event.message,
            questionKind: event.questionKind?.rawValue,
            recommendation: event.recommendation,
            acceptsRecommendation: event.acceptableRecommendation == nil ? nil : true
        )
        guard let data = try? JSONEncoder().encode(message),
              let line = String(data: data, encoding: .utf8)
        else { return 1 }
        output(line)

        if event.kind == .completed {
            let acknowledgement = MissionEvent(
                id: UUID().uuidString,
                missionID: mission.id,
                childWorkspaceID: mission.childWorkspaceID,
                childAgentUUID: mission.childAgentUUID,
                parentWorkspaceID: context.workspaceID,
                parentAgentUUID: context.agentUUID,
                kind: .acknowledged,
                message: "acknowledged",
                inReplyTo: event.id,
                timestamp: now()
            )
            guard append(acknowledgement, to: eventsURL) else { return 1 }
        }
        return 0
    }

    /// Parent-agent response. The question ID identifies the Mission; the
    /// current terminal identity must match its recorded parent.
    static func reply(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        eventsURL: URL = MissionEventCenter.defaultEventsURL,
        missionsURL: URL = MissionStore.defaultFileURL,
        confirmationTimeout: TimeInterval = 5,
        pollInterval: TimeInterval = 0.05
    ) -> Int32 {
        guard let context = parentContext(environment) else { return notAMissionTerminal(child: false) }
        let options = parseOptions(arguments, allowed: ["--event", "--message"], flags: ["--accept"])
        let accepts = options?["--accept"] != nil
        let written = options.flatMap { validMessage($0["--message"], limit: maxInstructionLength) }
        guard let options,
              let eventID = options["--event"],
              UUID(uuidString: eventID) != nil,
              accepts ? options["--message"] == nil : written != nil
        else {
            return usage(
                "reply --event <question-event-id> (\(messageUsage(options?["--message"], limit: maxInstructionLength)) | --accept)"
            )
        }
        var ledger = MissionLedgerReader(url: missionsURL)
        guard loadLedger(&ledger) else { return unreadableLedger(missionsURL) }
        guard let mission = ledger.missions.first(where: { mission in
            mission.parentWorkspaceID == context.workspaceID
                && mission.parentAgentUUID == context.agentUUID
                && mission.status == .active
                && mission.events.contains(where: {
                    $0.id == eventID && $0.kind == .question
                })
                && !mission.events.contains(where: {
                    $0.kind == .response && $0.inReplyTo == eventID
                })
        }) else {
            writeStandardError(
                "This question is not waiting for an answer from this terminal: it was already answered "
                    + "(perhaps by the user in Nirux), its Mission ended, or it belongs to another parent. "
                    + "Do not resend it."
            )
            return 4
        }
        let question = mission.events.first { $0.id == eventID && $0.kind == .question }
        guard let message = written ?? question?.acceptableRecommendation else {
            if let question { writeStandardError(nothingToAccept(question, field: "--message", handOver: "ask the user")) }
            return 4
        }

        let responseID = UUID().uuidString
        var response = MissionEvent(
            id: responseID,
            missionID: mission.id,
            childWorkspaceID: mission.childWorkspaceID,
            childAgentUUID: mission.childAgentUUID,
            parentWorkspaceID: context.workspaceID,
            parentAgentUUID: context.agentUUID,
            kind: .response,
            message: message,
            inReplyTo: eventID,
            timestamp: now
        )
        response.acceptedRecommendation = accepts ? true : nil
        guard append(response, to: eventsURL) else { return 1 }
        guard confirmationTimeout > 0 else { return 0 }

        let confirmed = waitForLedger(
            &ledger, timeout: confirmationTimeout, pollInterval: pollInterval
        ) { missions in
            missions.lazy.flatMap(\.events).contains(where: { $0.id == responseID }) ? true : nil
        }
        guard confirmed == nil else {
            let typed = mission.events.contains { $0.id == eventID && $0.expectsTypedAnswer == true }
            writeStandardOutput(typed
                ? "Answer sent. Nirux types it into the child's prompt once its turn is over."
                : "Answer sent. The child's `ask` prints it.")
            return 0
        }
        writeStandardError("The answer is queued but Nirux has not confirmed it yet; do not send it again.")
        return 3
    }

    /// Check `condition` against the ledger until it yields a value or
    /// `timeout` elapses (a zero timeout checks once). The ledger is decoded
    /// again only after Nirux saved it, and the poll interval backs off to
    /// `maxPollInterval` while nothing changes.
    private static func waitForLedger<Value>(
        _ ledger: inout MissionLedgerReader,
        timeout: TimeInterval,
        pollInterval: TimeInterval,
        until condition: ([Mission]) -> Value?
    ) -> Value? {
        let deadline = Date().addingTimeInterval(timeout)
        let initialInterval = max(0.01, pollInterval)
        var interval = initialInterval
        var changed = true
        while true {
            if changed, let value = condition(ledger.missions) { return value }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            Thread.sleep(forTimeInterval: min(interval, remaining))
            changed = ledger.refresh()
            interval = changed ? initialInterval : max(initialInterval, min(maxPollInterval, interval * 2))
        }
    }

    private static func childContext(_ environment: [String: String]) -> ChildContext? {
        guard environment["NIRUX_MISSION_HANDOFFS"] == "1",
              let missionID = environment["NIRUX_MISSION_ID"],
              let workspaceID = environment["NIRUX_WORKSPACE_ID"],
              let agentUUID = environment["NIRUX_AGENT_UUID"],
              UUID(uuidString: missionID) != nil,
              UUID(uuidString: workspaceID) != nil,
              UUID(uuidString: agentUUID) != nil
        else { return nil }
        return ChildContext(missionID: missionID, workspaceID: workspaceID, agentUUID: agentUUID)
    }

    private static func parentContext(_ environment: [String: String]) -> ParentContext? {
        guard environment["NIRUX_MISSION_HANDOFFS"] == "1",
              let workspaceID = environment["NIRUX_WORKSPACE_ID"],
              let agentUUID = environment["NIRUX_AGENT_UUID"],
              UUID(uuidString: workspaceID) != nil,
              UUID(uuidString: agentUUID) != nil
        else { return nil }
        return ParentContext(workspaceID: workspaceID, agentUUID: agentUUID)
    }

    /// `allowed` options take a value; `flags` take none and read as "".
    private static func parseOptions(
        _ arguments: [String], allowed: Set<String>, flags: Set<String> = []
    ) -> [String: String]? {
        var result: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            guard result[key] == nil else { return nil }
            if flags.contains(key) {
                result[key] = ""
                index += 1
                continue
            }
            guard allowed.contains(key), index + 1 < arguments.count else { return nil }
            result[key] = arguments[index + 1]
            index += 2
        }
        return result
    }

    /// An option that may be left out: `.some(nil)` then, nil when `parse`
    /// refuses it.
    private static func optional<Value>(_ raw: String?, _ parse: (String) -> Value?) -> Value?? {
        guard let raw else { return .some(nil) }
        return parse(raw).map { .some($0) }
    }

    /// A usage line's `--message`, saying why `raw` failed when its scalars did.
    private static func messageUsage(_ raw: String?, limit: Int = maxMessageLength) -> String {
        let message = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let failed = !message.isEmpty && message.count <= limit ? problem(with: message, limit: limit) : nil
        return "--message <1-\(limit) characters>" + (failed.map { " (\($0))" } ?? "")
    }

    private static func validMessage(_ raw: String?, limit: Int = maxMessageLength) -> String? {
        guard let raw else { return nil }
        let message = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return fits(message, limit: limit) ? message : nil
    }

    /// `--timeout` can shorten a wait but never extend it past the default:
    /// skills installed before waits were bounded still pass 900 seconds.
    static func validTimeout(_ raw: String?) -> TimeInterval? {
        guard let raw else { return defaultWaitTimeout }
        guard let value = TimeInterval(raw), value >= 0 else { return nil }
        return min(value, defaultWaitTimeout)
    }

    private static func nextParentEvent(
        context: ParentContext, in missions: [Mission]
    ) -> (Mission, MissionEvent)? {
        missions
            .filter {
                $0.parentWorkspaceID == context.workspaceID
                    && $0.parentAgentUUID == context.agentUUID
            }
            .flatMap { mission in
                mission.events.compactMap { event -> (Mission, MissionEvent)? in
                    guard event.kind == .question || event.kind == .completed,
                          event.parentConsumedAt == nil
                    else { return nil }
                    return (mission, event)
                }
            }
            .min(by: { $0.1.timestamp < $1.1.timestamp })
    }

    static func append(_ event: MissionEvent, to url: URL) -> Bool {
        guard var line = try? JSONEncoder().encode(event) else { return false }
        line.append(0x0A)
        if let error = QueueFile.append(line, to: url) {
            reportQueueFailure(url, code: error)
            return false
        }
        return true
    }

    /// Agent sandboxes often allow reads but block writes outside the
    /// project, so name the path and the cause instead of failing silently.
    private static func reportQueueFailure(_ url: URL, code: Int32) {
        writeStandardError(
            "Could not write the Mission queue at \(url.path): \(String(cString: strerror(code))). "
                + "If a sandbox blocks writes there, run the command outside the sandbox."
        )
    }

    /// Read the ledger once. A missing file is an empty ledger, since Nirux
    /// creates it with the first Mission; any other failure is status 1.
    private static func loadLedger(_ ledger: inout MissionLedgerReader) -> Bool {
        ledger.refresh() || ledger.isMissing
    }

    private static func unreadableLedger(_ url: URL) -> Int32 {
        writeStandardError("Could not read the Mission ledger at \(url.path).")
        return 1
    }

    private static func usage(_ synopsis: String) -> Int32 {
        writeStandardError("Usage: \"$NIRUX_CLI_PATH\" --mission \(synopsis)")
        return 2
    }

    private static func notAMissionTerminal(child: Bool) -> Int32 {
        writeStandardError(child
            ? "Run this from the agent terminal of a Nirux Mission workspace."
            : "Run this from a Nirux terminal opened after Mission handoffs were enabled.")
        return 2
    }

    private static func writeStandardOutput(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        FileHandle.standardOutput.write(data)
    }

    private static func writeStandardError(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        FileHandle.standardError.write(data)
    }
}

// MARK: - tell (parent → child)

// An extension only to keep the enum's body under swiftlint's
// type_body_length; it uses the enum's private helpers.
extension MissionEventCLI {
    /// Parent-agent instruction for the child on `--branch`: Nirux types it
    /// into the child's prompt once it is free (see
    /// `AgentStatusMachine.isPromptFree`). Waits for that like `ask` waits
    /// for an answer, and running the same command again resumes the wait
    /// instead of sending the text twice.
    static func tell(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: () -> TimeInterval = { Date().timeIntervalSince1970 },
        eventsURL: URL = MissionEventCenter.defaultEventsURL,
        missionsURL: URL = MissionStore.defaultFileURL,
        pollInterval: TimeInterval = 0.2
    ) -> Int32 {
        guard let context = parentContext(environment) else { return notAMissionTerminal(child: false) }
        let options = parseOptions(arguments, allowed: ["--branch", "--message", "--timeout"])
        guard let options,
              let branch = options["--branch"],
              let message = validMessage(options["--message"], limit: maxInstructionLength),
              let timeout = validTimeout(options["--timeout"])
        else {
            return usage(
                "tell --branch <child-branch> \(messageUsage(options?["--message"], limit: maxInstructionLength)) [--timeout <seconds>]"
            )
        }
        var ledger = MissionLedgerReader(url: missionsURL)
        guard loadLedger(&ledger) else { return unreadableLedger(missionsURL) }
        // A branch reopened in a new worktree has a newer Mission.
        guard let mission = ledger.missions.filter({
            $0.parentWorkspaceID == context.workspaceID
                && $0.parentAgentUUID == context.agentUUID
                && $0.branch == branch
                && $0.oneWay != true
        }).max(by: { $0.createdAt < $1.createdAt }) else {
            writeStandardError("No Mission on branch \(branch) was started from this terminal.")
            return 4
        }
        guard mission.deliveryAgent != nil else {
            writeStandardError("Nirux delivers messages only to a Claude Code, Codex or Antigravity child; this one runs \(mission.childAgentKind).")
            return 4
        }
        if mission.childAgent == .agy, MissionPromptText.startsWithSlashCommand(message) {
            writeStandardError("Antigravity runs a slash command itself, with no turn to end, which would hold the messages after it: "
                + "send the request in words.")
            return 2
        }
        let sentAt = now()
        let instructionID = instructionID(for: message, in: mission, now: sentAt)
        if !mission.events.contains(where: { $0.id == instructionID }) {
            let instruction = MissionEvent(
                id: instructionID,
                missionID: mission.id,
                childWorkspaceID: mission.childWorkspaceID,
                childAgentUUID: mission.childAgentUUID,
                parentWorkspaceID: context.workspaceID,
                parentAgentUUID: context.agentUUID,
                kind: .instruction,
                message: message,
                timestamp: sentAt
            )
            guard append(instruction, to: eventsURL) else { return 1 }
        }

        // True once typed, false once Nirux gave it up.
        let typed = waitForLedger(&ledger, timeout: timeout, pollInterval: pollInterval) { missions in
            missions.lazy.flatMap(\.events).first { $0.id == instructionID }.flatMap { event in
                event.childConsumedAt != nil ? true : event.expiredAt != nil ? false : nil
            }
        }
        let codex = mission.childAgent == .codex
        if typed == true {
            writeStandardOutput(codex ? "Nirux handed the message to the child's Codex, which starts it as a prompt."
                : "Nirux typed the message into the child's prompt.")
            return 0
        }
        if typed == false {
            writeStandardError("Nirux gave the message up; a [Nirux Mission] line in your prompt says why. Do not run this command again.")
            return 4
        }
        writeStandardError(
            (codex ? "Not handed over yet: the child's Codex is working, waits on a dialog, or hasn't said which conversation it runs. "
                + "Nirux hands it over at its next turn end"
                : "Not typed yet: the child is working, a dialog is open, or someone is typing at its prompt. "
                    + "Nirux types it at the child's next free prompt")
                + ", for a day at most; past an hour, a line tells you "
                + "what holds it. Run the "
                + "exact same command again to keep waiting; it does not send the message twice."
        )
        return 3
    }

    /// Identical instructions share a derived ID, like questions (see
    /// `questionID`), so a rerun before Nirux drained the queue queues the
    /// same event. The text gets a new ID once it was typed more than
    /// `answerReplayWindow` ago, or was never typed within
    /// `instructionLifetime`.
    private static func instructionID(for message: String, in mission: Mission, now: TimeInterval) -> String {
        func derivedID(_ generation: Int) -> String {
            derivedEventID([
                "nirux.mission.instruction",
                mission.id,
                mission.parentWorkspaceID,
                mission.parentAgentUUID,
                String(generation),
                message
            ])
        }
        let instructions = mission.events.filter { $0.kind == .instruction }
        let recorded = Set(instructions.map(\.id))
        let settled = Set(instructions.compactMap { event -> String? in
            let over = event.childConsumedAt.map { now - $0 >= answerReplayWindow }
                ?? (now >= event.instructionDeadline || event.expiredAt != nil)
            return over ? event.id : nil
        })
        var current = derivedID(0)
        var generation = 0
        while recorded.contains(current) {
            let next = derivedID(generation + 1)
            guard settled.contains(current) || recorded.contains(next) else { break }
            current = next
            generation += 1
        }
        return current
    }
}
