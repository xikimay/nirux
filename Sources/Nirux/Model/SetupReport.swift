import Foundation
import NiruxCore

/// `read_setup`, for every agent Nirux starts.
enum SetupTool {
    static let name = "read_setup"

    static var definition: [String: Any] {
        LeadTools.definition(
            name, title: "Read what is set up in Nirux",
            description: """
                What is set up in Nirux for this space and what isn't: coding agents, GitHub, the Lead and its team, the merge queue, what \
                agents may do alone, the iPhone, kept agents, the space's rules. Call it when the user asks to set up or configure Nirux, \
                what else they could turn on, or why one of these does nothing. It changes nothing: what isn't set up comes with its step, \
                for you to give the user, or to do or ask for with \(ChangeSetupTool.name).
                """,
            properties: [:], required: [], readOnly: true
        )
    }
}

/// What a space has of the features that need a setup.
struct SetupReport: Sendable {
    struct Queue: Sendable {
        /// Nil: the space has no repository anchor.
        let repository: String?
        /// Why it can't start; nil when it can.
        let problem: String?
        /// Why it takes no pull request a task queues itself.
        var trainProblem: String?
    }

    struct Feature: Equatable, Sendable {
        let name: String
        let state: String
        /// What sets it up; nil once it is.
        var step: String?
    }

    let space: String
    let spaceID: String
    let repositories: [String]
    let checklist: OnboardingChecklist
    let settings: PersistedSettings
    /// With only the rights that count (`GivenRights`).
    let defaults: SpaceDefaults
    /// Why `defaults` isn't all the user chose (`SpaceDefaultsStore.Loaded.problem`).
    let defaultsProblem: String?
    var uncountedRights: String?
    var rightEnds: [MergeRight: Date] = [:]
    /// What the open setup card asks the user (`SetupAsk.titles`).
    var asked: [String] = []
    /// Why Nirux won't write board.json (`BoardConfigStore.ReadOnlyReason`).
    let boardProblem: String?
    let hasLead: Bool
    var phone = PhoneSetup.waits(.server)
    /// What the user may send to their server.
    var shares: [CloudShare] = []
    let keptAgents: [String]
    let queues: [Queue]
    let hasRules: Bool

    private var isGeneral: Bool { spaceID == WorkspaceProfile.defaultID }
    private var values: SetupSetting.Values { .init(space: defaults, app: settings, hasLead: hasLead) }

    /// The most useful first.
    var features: [Feature] {
        [agents, repository, git, gitHub, lead, mergeQueue, rights, cloud, sharing, kept, planLimit, rules].compactMap(\.self)
    }

    var text: String {
        let (waiting, ready) = (features.filter { $0.step != nil }, features.filter { $0.step == nil })
        let sections: [String?] = [
            "Nirux in the space “\(space)”, the most useful first in each list."
                + (defaultsProblem.map { " Some choices below may not be the user's: \($0)" } ?? ""),
            "Set up:\n" + ready.map { "- \($0.name): \($0.state)" }.joined(separator: "\n"),
            waiting.isEmpty ? nil : "Not set up:\n" + waiting.map { "- \($0.name): \($0.state) Step: \($0.step ?? "")" }.joined(separator: "\n"),
            asked.isEmpty ? nil : "A card waits for the user's answer: \(asked.joined(separator: "; ")).",
            whatAnAgentSets,
            "Everything else is the user's click in Nirux. Give them the steps that serve what they asked, not the whole list, and never write "
                + "Nirux's own files to change one: a right found there doesn't count. Sign-ins, tokens and pairing codes are theirs alone: never ask for them.",
        ]
        return sections.compactMap(\.self).joined(separator: "\n\n")
    }

    private var whatAnAgentSets: String {
        let settings = SetupSetting.openLines(values, inSpace: spaceID).map { "- " + $0 }
        let steps = SetupAsk.Step.allCases.map { "\"\($0.rawValue)\" (\($0.title))" }.joined(separator: ", ")
        return """
            \(ChangeSetupTool.name) does this when the user asks: the settings of a repository's merge queue, {"merge_queue": {"repo": "…"}}, \
            and any of these, {"settings": {"name": value}}. What you may set, it sets at once, with Undo. The user's click, it asks for on a card.
            \(settings.joined(separator: "\n"))
            Your own idea, not their request: name it in "proposed" too. Only they can do these, from the card's buttons, in "user_steps": \(steps).
            Without that tool, the same from your terminal:
            \(AgentToolCLI.command(ChangeSetupTool.name))
            """
    }

    // MARK: Each feature

    private var agents: Feature {
        let found = checklist.agents.found.map(\.productName)
        return found.isEmpty
            ? Feature(name: "Coding agents", state: "none where Nirux looks, though you may be one.", step: "⌘P › Show Getting Started installs one, then the user signs in.")
            : Feature(name: "Coding agents", state: "\(found.joined(separator: ", ")) installed. Nirux can't tell whether each is signed in.")
    }

    private var repository: Feature {
        if isGeneral {
            return Feature(name: "Repository", state: "General holds none.", step: "Space › New Space… makes a space for one, or create_space if you have it.")
        }
        return repositories.isEmpty
            ? Feature(name: "Repository", state: "none.", step: "Space Settings › General › Add Repository…, or edit_space if you have it.")
            : Feature(name: "Repository", state: "\(repositories.joined(separator: ", ")).")
    }

    private var git: Feature? {
        checklist.tools.commandLineTools ? nil
            : Feature(name: "Git", state: "missing.", step: "⌘P › Show Getting Started › Install Tools; macOS asks the user.")
    }

    private var gitHub: Feature {
        switch checklist.tools.gitHub {
        case .signedIn:
            Feature(name: "GitHub", state: "gh has an account. If GitHub refuses it, gh auth status says so.")
        case .signedOut:
            Feature(name: "GitHub", state: "gh isn't signed in.", step: "⌘P › Show Getting Started › Sign In.")
        case .missing(let canInstall):
            Feature(
                name: "GitHub", state: "no gh from Homebrew, where Nirux looks for it: no pull request, check or merge queue.",
                step: canInstall ? "⌘P › Show Getting Started › Connect."
                    : "the user installs Homebrew in its usual folder (brew.sh), then ⌘P › Show Getting Started › Connect."
            )
        }
    }

    private var lead: Feature {
        let name = "Lead and team"
        guard !isGeneral else {
            return Feature(name: name, state: "General has no Lead and no merge queue.", step: "a space for the repository, then its Space Settings › Lead.")
        }
        guard defaults.hasTeam else {
            return Feature(name: name, state: "off.", step: "Space Settings › Lead › Lead and team. A Lead spends their plan as any agent does.")
        }
        return hasLead ? Feature(name: name, state: "on.")
            : Feature(name: name, state: "on, without a Lead.", step: "Space Settings › Lead turns the Lead on.")
    }

    private var mergeQueue: Feature? {
        guard !isGeneral else { return nil }
        let name = "Merge queue"
        guard defaults.hasTeam else {
            return Feature(name: name, state: "off with the team.", step: "the Lead and team first, then Space Settings › Board.")
        }
        let isSignedIn = checklist.tools.gitHub == .signedIn
        let ready = queues.filter { $0.problem == nil }.compactMap(\.repository)
        let problems = boardProblem.map { [$0] } ?? queues.compactMap { queue in queue.problem.map { (queue.repository.map { $0 + ": " } ?? "") + $0 } }
        let state = [ready.isEmpty ? nil : "its settings are ready for \(ready.joined(separator: ", "))."] + problems + [
            isSignedIn ? nil : "It merges through gh, which has no account here.",
            defaults.mergeRights.contains(.leadStartsQueue) && (ready.isEmpty || !isSignedIn) ? "The Lead may start it already, to no effect until then." : nil,
        ]
        let steps = [
            isSignedIn ? nil : "GitHub first",
            boardProblem != nil ? "the file first, as said above: Space Settings can't save it meanwhile" : problems.isEmpty ? nil : "\(ChangeSetupTool.name) with merge_queue, which reads them from git and GitHub (the user finds them in Space Settings › Board)",
        ].compactMap(\.self)
        return Feature(
            name: name, state: state.compactMap(\.self).joined(separator: " "),
            step: steps.isEmpty ? nil : steps.joined(separator: ", then ") + "."
        )
    }

    private var rights: Feature {
        func may(_ allowed: Bool, _ what: String) -> String { (allowed ? "may " : "may not ") + what }
        let merges = defaults.mergeRights
        func until(_ right: MergeRight) -> String { rightEnds[right].map { " until \(MergeRule.time($0))" } ?? "" }
        let trainProblems = queues.filter { $0.problem == nil }.map(\.trainProblem)
        let lead = defaults.hasTeam && !isGeneral ? [
            "the Lead " + may(defaults.leadStartsTasksWithoutAsking, "start tasks without asking"),
            "the Lead " + may(merges.contains(.leadStartsQueue), "start the merge queue") + until(.leadStartsQueue)
                + (merges.isSuperset(of: [.leadStartsQueue, .leadSkipsLocalReview])
                    ? ", without a local code review" + until(.leadSkipsLocalReview) : ""),
            "tasks " + may(merges.contains(.tasksQueue), "queue their own pull request") + until(.tasksQueue)
                + (merges.contains(.tasksQueue) && !trainProblems.isEmpty && !trainProblems.contains(nil)
                    ? " (to no effect: \(trainProblems.compactMap(\.self)[0]))" : ""),
        ] : []
        let tasks = defaults.hasTeam ? ["tasks " + may(defaults.tasksCanManageSpaces(inSpace: spaceID), "manage spaces")] : []
        let modes = [
            "Claude Code starts in " + defaults.claudeMode(settings: settings.claudeLaunchMode ?? .default).displayName,
            "Codex in " + defaults.codexMode(settings: settings.codexLaunchMode ?? .default).displayName,
            "Antigravity in " + defaults.agyMode(settings: settings.agyLaunchMode ?? .auto).displayName,
        ]
        return Feature(
            name: "What agents may do alone",
            state: (lead + tasks + modes).joined(separator: "; ") + ". The user changes these in Space Settings › Lead and Space Settings › Defaults."
                + (uncountedRights.map { " " + $0 } ?? "")
        )
    }

    /// Every step to an iPhone, in order, and the next one alone.
    private var cloud: Feature {
        let road = phone.road + [values.showsTasksInCloud ? "this space's tasks show there" : "this space's tasks don't show there"]
        return Feature(
            name: "iPhone and Nirux Cloud", state: road.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "; ") + ".",
            step: phone.isPaired == nil ? "the user's Test Connection, in Settings › Nirux Cloud, says more and has Nirux check again. Then call \(SetupTool.name)."
                : phone.nextStep(showsTasks: values.showsTasksInCloud)
        )
    }

    private var sharing: Feature? {
        guard settings.cloudServer != nil else { return nil }
        let places = [SetupSetting.Place.defaults, .cloud].map { place in
            "In \(place.rawValue): " + shares.filter { $0.place == place }
                .map { "“\($0.title)” (\($0.isOn ? "on" : "off")): \($0.leaves)" }.joined(separator: " ")
        }
        return Feature(
            name: "What leaves this Mac for their server", state: "each is the user's switch, and one Settings doesn't show isn't offered by "
                + "their server. " + places.joined(separator: " ")
        )
    }

    private var kept: Feature {
        keptAgents.isEmpty
            ? Feature(name: "Kept agents", state: "none.", step: "⌘P › Promote to Agent… keeps the task on screen as an agent that can wake itself.")
            : Feature(name: "Kept agents", state: "\(keptAgents.joined(separator: ", ")).")
    }

    private var planLimit: Feature {
        let name = "Going on with the other agent at a plan limit"
        let mode = defaults.effectiveQuotaContinuityMode
        let steps = [
            Set(checklist.agents.found).isSuperset(of: [.claude, .codex]) ? nil : "install both Claude Code and Codex",
            settings.showClaudeUsageLimits ? nil : "Settings › Agents › Show plan usage limits in the title bar",
            mode == .off ? "Space Settings › Defaults › Quota handoff (their work then goes to the other provider)" : nil,
        ].compactMap(\.self)
        guard !steps.isEmpty else { return Feature(name: name, state: mode == .ask ? "asks the user first." : "on.") }
        return Feature(
            name: name, state: mode == .off ? "off." : "on, to no effect yet.", step: steps.joined(separator: ", then ") + "."
        )
    }

    private var rules: Feature {
        hasRules ? Feature(name: "The space's rules", state: "written; every Claude Code and Codex session of the space starts with them.")
            : Feature(name: "The space's rules", state: "none.", step: "Space Settings › Brief: what every Claude Code and Codex session of the space should know.")
    }
}
