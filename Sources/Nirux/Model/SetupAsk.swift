import Foundation

/// What `change_setup` asks the user on a card (docs/design/agreements.md, "The setup card"): the agent names
/// catalogue settings, values and steps, and every word is Nirux's.
struct SetupAsk: Equatable {
    struct Setting: Equatable {
        let name: String
        let value: SetupSetting.Value
        /// The agent's idea, not the user's request.
        var isProposed = false

        var line: String { "\(name)=\(value.json)" }
    }

    /// What only the user can do.
    enum Step: String, CaseIterable, Sendable {
        case gitHub = "github"
        case iPhone = "iphone"

        var line: String { Self.prefix + rawValue }
        fileprivate static let prefix = "step:"
    }

    /// What the card is worded from.
    struct State {
        var values: SetupSetting.Values
        var gitHub = GitHubCLIStatus.signedOut
        var phone = PhoneSetup()

        func isDone(_ step: Step) -> Bool {
            switch step {
            case .gitHub: gitHub == .signedIn
            case .iPhone: phone.isPaired == true
            }
        }
    }

    static let kind = "setup"
    /// The line that puts the space's tasks on the iPhone.
    static let sharesTasks = "\(SpaceDefaults.CodingKeys.cloudJournal.rawValue)=true"

    var settings: [Setting] = []
    var steps: [Step] = []

    var isEmpty: Bool { settings.isEmpty && steps.isEmpty }

    init(settings: [Setting] = [], steps: [Step] = []) { (self.settings, self.steps) = (settings, steps) }

    /// `lines` of `ask`, all by default.
    init(_ ask: Ask, _ lines: [String]? = nil, inSpace spaceID: String) {
        self.init(lines: lines ?? ask.lines, proposed: (ask.option ?? "").split(separator: ",").map(String.init), inSpace: spaceID)
    }

    /// The file may hold any line: one no card of Nirux's has is dropped.
    init(lines: [String], proposed: [String] = [], inSpace spaceID: String) {
        let known = SetupSetting.named(inSpace: spaceID)
        for line in lines {
            if line.hasPrefix(Step.prefix) {
                if let step = Step(rawValue: String(line.dropFirst(Step.prefix.count))) { steps.append(step) }
                continue
            }
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let setting = known[parts[0]],
                  let value = setting.choices.first(where: { $0.json == parts[1] }), setting.isAskable(value) else { continue }
            settings.append(Setting(name: parts[0], value: value, isProposed: proposed.contains(parts[0])))
        }
    }

    /// Without what is set or done already.
    func left(in state: State, ofSpace spaceID: String) -> SetupAsk {
        let known = SetupSetting.named(inSpace: spaceID)
        return SetupAsk(settings: settings.filter { known[$0.name]?.value(state.values) != $0.value }, steps: steps.filter { !state.isDone($0) })
    }

    func subtracting(_ other: SetupAsk) -> SetupAsk {
        let lines = other.settings.map(\.line)
        return SetupAsk(settings: settings.filter { !lines.contains($0.line) }, steps: steps.filter { !other.steps.contains($0) })
    }

    /// Those that are for all of Nirux.
    func everywhere(inSpace spaceID: String) -> [String] {
        let known = SetupSetting.named(inSpace: spaceID)
        return settings.filter { known[$0.name]?.place.isSpaces == false }.map(\.line) + steps.map(\.line)
    }

    func titles(inSpace spaceID: String) -> [String] {
        let known = SetupSetting.named(inSpace: spaceID)
        return settings.compactMap { asked in known[asked.name]?.line(asked.value) } + steps.map(\.title)
    }

    func card(_ state: State, inSpace spaceID: String) -> AskCard {
        let known = SetupSetting.named(inSpace: spaceID)
        let ticks = settings.compactMap { asked in
            known[asked.name].map { setting in
                AskCard.Line(
                    // The tick of the agent's idea says nothing of the same thing the user asks for since.
                    id: asked.line, thing: asked.isProposed ? "proposed " + asked.name : asked.name, title: setting.line(asked.value),
                    detail: (asked.isProposed ? "The agent’s idea. " : "") + setting.gives(asked.value, state.values),
                    warnings: setting.warnings(asked.value, state.values),
                    startsTicked: !asked.isProposed && !setting.isNeverTicked(asked.value)
                )
            }
        }
        let proposed = settings.filter(\.isProposed).map(\.name), buttons = steps.map { $0.askLine(state) }
        return AskCard(
            subject: .init(kind: Self.kind, scope: spaceID), option: proposed.isEmpty ? nil : proposed.joined(separator: ","),
            verb: ticks.isEmpty ? "needs you to finish the setup" : "wants to change the setup",
            question: Self.question(ticks.map(\.title), buttons.map(\.title)),
            text: "What is ticked changes now, with Undo on this task’s row for an hour.",
            lines: ticks + buttons, yes: "Allow", leavingIsNo: true
        )
    }
}

private extension SetupAsk {
    static func question(_ ticks: [String], _ steps: [String]) -> String {
        switch (ticks.count, steps.count) {
        case (0, 1): "\(steps[0])?"
        case (0, let count): "Finish \(count) steps only you can do?"
        case (1, _): "Set “\(ticks[0])”?"
        case (let count, _): "Change \(count) settings?"
        }
    }
}

extension SetupAsk.Step {
    var title: String {
        switch self {
        case .gitHub: "Sign in to GitHub"
        case .iPhone: "Pair your iPhone"
        }
    }

    fileprivate func askLine(_ state: SetupAsk.State) -> AskCard.Line {
        switch self {
        case .gitHub:
            let (detail, button) = state.gitHub == .missing(canInstall: false)
                ? ("It needs Homebrew first, in its usual folder.", "Open brew.sh…")
                : ("For pull requests, checks and the merge queue. You sign in with GitHub, in a terminal and your browser."
                    + (state.gitHub == .signedOut ? "" : " It installs GitHub’s command-line tool first."), "Sign In…")
            return AskCard.Line(id: line, thing: rawValue, title: title, detail: detail, button: button)
        case .iPhone:
            let step = state.phone.stepLeft(hasServer: state.values.app.cloudServer != nil)
            return AskCard.Line(id: line, thing: step.rawValue, title: step.title, detail: step.detail, button: step.button)
        }
    }
}

// MARK: - What a yes gives

extension SetupSetting {
    /// Whether a click on a card sets it. Turning the team off closes the Lead and the Board, which ask first themselves;
    /// keeping no conversation deletes some, which no Undo brings back.
    func isAskable(_ value: Value) -> Bool {
        value != .flag(false) || ![Key.team.rawValue, Key.keepsConversations.rawValue].contains(name)
    }

    /// Agents then act with nobody asked, or nothing refused: the user ticks it, whoever asked for it.
    func isNeverTicked(_ value: Value) -> Bool {
        MergeRight(rawValue: name) != nil && value == .flag(true) || Self.unguardedModes.contains(value) && Self.modes.keys.contains(name)
            || name == Key.claudeDeniesIrreversible.rawValue && value == .flag(false)
    }

    private typealias Key = SpaceDefaults.CodingKeys
    private static let modes = [
        Key.claudeLaunchMode.rawValue: "Claude Code", Key.codexLaunchMode.rawValue: "Codex", Key.agyLaunchMode.rawValue: "Antigravity",
    ]
    private static let unguardedModes: [Value] = [
        .word(ClaudeLaunchMode.bypassPermissions.rawValue), .word(CodexLaunchMode.fullAuto.rawValue), .word(CodexLaunchMode.bypass.rawValue),
        .word(CodexLaunchMode.fullAccess.rawValue), .word(AgyLaunchMode.bypassPermissions.rawValue),
    ]

    /// With its value: a narrow card cuts the end of a long title.
    func gives(_ value: Value, _ values: Values) -> String {
        if let agent = Self.modes[name] { return "New \(agent) sessions here start in \(label(value))." }
        return switch (name, value) {
        case (_, .flag(true)) where readsTurns: PersistedSettings.turnReadingText
        case ("triageCIFailures", .flag(true)): "When a test outside the change fails, Sonnet reads the errors and the test’s source."
        case ("generateTaskNames", .flag(true)): "Haiku reads each new task’s description, for its title and goal."
        case ("showCatchUp", .flag(false)): "Nirux no longer says which tasks finished, nor what merged without asking, while you were away."
        case (Key.team.rawValue, _): "This space gets a Lead, a Board and a merge queue."
        case (Self.leadName, _):
            "An agent in a workspace of its own, which starts this space’s tasks and follows them."
                + (values.space.hasTeam ? "" : " It turns on “Lead and team” too.")
        case (Key.leadStartsTasks.rawValue, .flag(true)): "The Lead no longer shows you a task before it starts it."
        case (Key.leadStartsTasks.rawValue, _): "You see each task the Lead proposes, and start it yourself."
        case (Key.leadStartsMergeQueue.rawValue, .flag(true)):
            "Pull requests merge without asking you once every check passes. Workflow changes, conflicts and dry-run builds still need you."
        case (Key.leadStartsMergeQueueWithoutLocalReview.rawValue, .flag(true)):
            "What the Lead merges needs no local code review any more. GitHub’s checks still have to pass."
        case (Key.tasksQueuePullRequests.rawValue, .flag(true)):
            "A task’s pull request merges with the next train without asking you, after the same checks and a code review of its last commit."
        case (Key.leadDailyPass.rawValue, .flag(true)): "Once a day, the Lead reviews the day and suggests rules. Only you add one."
        case (Key.reviewChecklist.rawValue, .flag(true)): "Claude Code’s reviews look again for what they found several times in this space."
        case (Key.reviewChecklist.rawValue, _): "Claude Code’s reviews no longer look for what they found several times in this space."
        case (Key.leadGroupsResults.rawValue, .flag(true)): "Tasks’ results reach the Lead every three minutes. Questions arrive at once."
        case (Key.leadFreshStart.rawValue, .flag(true)):
            "After an idle hour, a Claude Lead past 200k tokens starts a new conversation. Tasks, questions and the brief stay."
        case (Key.dayPlan.rawValue, .flag(true)): "You and the Lead plan features, to-dos and steps in the sidebar."
        case (Key.prFollowUp.rawValue, .flag(true)):
            "Idle Claude tasks fix conflicts, failed checks and review comments on their pull request, up to three rounds."
        case (Key.resumeWorkOnRelaunch.rawValue, .flag(true)): "The Lead and the tasks at work go on by themselves when Nirux starts again."
        case (Key.continueAtPlanLimit.rawValue, .flag(true)):
            "When a full plan limit stops a task, the next agent this space allows goes on with it."
                + (values.app.showClaudeUsageLimits ? "" : " No effect until Settings › Agents shows plan usage limits in the title bar.")
        case (Key.quotaContinuityLead.rawValue, .flag(true)): "At a full plan limit, an idle Lead goes on with the next agent this space allows."
        case (Key.quotaContinuityKept.rawValue, .flag(true)): "At a full plan limit, a kept agent goes on with the next agent this space allows."
        case (Key.quotaContinuitySquads.rawValue, .flag(true)):
            "At a full plan limit, the next agent this space allows takes the Squad seat. A kept agent’s seat needs its own switch too."
        case (Key.tasksManageSpaces.rawValue, .flag(true)): "Tasks create and edit spaces, and move tasks between them. Deleting a space still needs you."
        case (Key.claudeModelSplit.rawValue, .flag(true)): "New Claude Leads run Fable, and every Claude subagent Opus."
        case (Key.claudeModelSplit.rawValue, _): "Claude Code chooses the model of new Leads and of subagents."
        case (Key.knowledgeBricks.rawValue, .flag(true)): "Agents start with the facts you kept about this space, up to about 750 tokens a session."
        case (Key.cloudJournal.rawValue, .flag(true)):
            values.app.cloudServer == nil ? "Nothing leaves this Mac until Settings › Nirux Cloud has a server." : "On your Nirux Cloud server and iPhone."
        case (Key.cloudAgentProfiles.rawValue, .flag(true)):
            "Paired iPhones see the promoted agents’ names, spaces, appearance, CLI and status. Read-only."
        case (Key.claudeTrustsRepositories.rawValue, .flag(true)): "In auto mode, Claude Code pushes to them and opens pull requests as if they were yours."
        case (Key.claudeDeniesIrreversible.rawValue, .flag(false)):
            "Claude Code no longer refuses common commands on .env files, ~/.ssh or Git history that could lose work."
        case (Key.claudeSandbox.rawValue, .flag(true)):
            "Commands can’t use the network or write outside their folder."
        case (Key.claudeSandbox.rawValue, _): "Claude Code’s permissions alone decide what a command may do."
        case (Key.keepsConversations.rawValue, .flag(true)):
            "Nirux keeps a copy of each conversation started here for a year, on this Mac. Claude Code deletes them after 30 days."
        case (Key.taskBudget.rawValue, .number(0)): "A task no longer warns, whatever it spends."
        case (Key.taskBudget.rawValue, _): "What a task may spend in 7 days before its row warns and its pull request’s follow-ups wait."
        default: "Sets it to \(label(value))."
        }
    }

    /// What it spends, sends off this Mac or can't take back.
    func warnings(_ value: Value, _ values: Values) -> [String] {
        if let other = needs(value, values) { return ["Does nothing without “\(other)”."] + costs(value, values) }
        return costs(value, values)
    }

    private func costs(_ value: Value, _ values: Values) -> [String] {
        if let agent = Self.modes[name] {
            guard case .word(let mode) = value, !isNeverTicked(value) else { return ["Commands run without asking you."] }
            return switch mode {
            case "default": ["\(agent)’s own configuration decides, and may run commands without asking you."]
            case "auto": ["Commands that \(agent) finds safe run without asking you."]
            case CodexLaunchMode.workspaceWrite.rawValue: ["Commands run in \(agent)’s sandbox without asking you."]
            case ClaudeLaunchMode.acceptEdits.rawValue: ["Edits and file commands run without asking you."]
            case AgyLaunchMode.acceptEdits.rawValue: ["Files are edited without asking you."]
            default: []
            }
        }
        guard value != .flag(false) else {
            return name == Key.claudeDeniesIrreversible.rawValue ? ["What such a command loses or gives away can’t be undone."]
                : name == Key.claudeSandbox.rawValue ? ["Commands can then use the network and write outside their folder."]
                : name == "showCatchUp" ? ["What merged and you weren’t told of yet, you won’t be."] : []
        }
        let kept = values.space.mergeRights.intersection(values.space.hasTeam ? [.leadStartsQueue] : MergeRight.allCases)
        let back = kept.isEmpty ? [] : ["What you allowed to merge without asking you counts again."]
        return switch name {
        case Key.team.rawValue: back
        case "alertOnlyWhenClaudeAsks", "showTurnStatus", "triageCIFailures", "generateTaskNames": ["Uses your Claude plan."]
        case Self.leadName: ["It starts now, on your \(values.space.preferredLeadAgent.productName) plan."] + back
        case Key.leadStartsTasks.rawValue: ["Each task uses its agent’s plan."]
        case Key.leadStartsMergeQueue.rawValue where values.space.leadStartsMergeQueueWithoutLocalReview == true:
            ["A merge can’t be taken back.", "“Allow without local code review” is on: the Lead merges without one."]
        case Key.leadStartsMergeQueue.rawValue, Key.tasksQueuePullRequests.rawValue: ["A merge can’t be taken back."]
        case Key.claudeSandbox.rawValue: ["Claude Code may then run commands without asking you."]
        case Key.leadDailyPass.rawValue, Key.prFollowUp.rawValue, Key.resumeWorkOnRelaunch.rawValue: ["Uses your plan without a word from you."]
        case Key.continueAtPlanLimit.rawValue: ["The task’s request and progress go to the other provider, on that plan."]
        case Key.quotaContinuityLead.rawValue, Key.quotaContinuityKept.rawValue, Key.quotaContinuitySquads.rawValue:
            ["A summary of its work goes to the other provider, on that plan."]
        case Key.cloudJournal.rawValue: [SpaceDefaults.cloudSharing]
        case Key.cloudAgentProfiles.rawValue: ["Leaves this Mac for your Nirux Cloud server."]
        default: []
        }
    }
}
