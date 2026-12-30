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
                for you to give the user.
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
    }

    struct Feature: Equatable, Sendable {
        let name: String
        let state: String
        /// What sets it up; nil once it is.
        var step: String?
    }

    let space: String
    let isGeneral: Bool
    let repositories: [String]
    let checklist: OnboardingChecklist
    let settings: PersistedSettings
    let defaults: SpaceDefaults
    let hasLead: Bool
    let keptAgents: [String]
    let queues: [Queue]
    let hasRules: Bool

    /// The most useful first.
    var features: [Feature] {
        [agents, repository, git, gitHub, lead, mergeQueue, rights, cloud, kept, planLimit, rules].compactMap(\.self)
    }

    var text: String {
        let (waiting, ready) = (features.filter { $0.step != nil }, features.filter { $0.step == nil })
        let sections = [
            "Nirux in the space “\(space)”, the most useful first in each list.",
            "Set up:\n" + ready.map { "- \($0.name): \($0.state)" }.joined(separator: "\n"),
            waiting.isEmpty ? nil : "Not set up:\n" + waiting.map { "- \($0.name): \($0.state) Step: \($0.step ?? "")" }.joined(separator: "\n"),
            "No tool changes these settings yet. Give the user the steps that serve what they asked, not the whole list, and never write "
                + "Nirux's own files to change one: each right is theirs to give. Sign-ins, tokens and pairing codes are theirs alone: never ask for them.",
        ]
        return sections.compactMap(\.self).joined(separator: "\n\n")
    }

    // MARK: Each feature

    private var agents: Feature {
        let found = checklist.agents.found.map(\.productName)
        return found.isEmpty
            ? Feature(name: "Coding agents", state: "none found.", step: "⌘P › Show Getting Started installs one, then the user signs in.")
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
        case .signedIn: Feature(name: "GitHub", state: "gh is signed in.")
        case .signedOut: Feature(name: "GitHub", state: "gh isn't signed in.", step: "the user runs gh auth login in a terminal.")
        case .missing: Feature(
            name: "GitHub", state: "no gh from Homebrew, where Nirux looks for it: no pull request, check or merge queue.",
            step: "brew install gh, which you may run if they agree, then the user runs gh auth login."
        )
        }
    }

    private var lead: Feature {
        guard defaults.hasTeam else {
            return Feature(name: "Lead and team", state: "off.", step: "Space Settings › Lead › Lead and team. A Lead spends their plan as any agent does.")
        }
        return hasLead ? Feature(name: "Lead and team", state: "on.")
            : Feature(name: "Lead and team", state: "on, without a Lead.", step: "Space Settings › Lead turns the Lead on.")
    }

    private var mergeQueue: Feature {
        let name = "Merge queue"
        guard defaults.hasTeam else {
            return Feature(name: name, state: "off with the team.", step: "the Lead and team first, then Space Settings › Board.")
        }
        let problems = queues.compactMap { queue in queue.problem.map { (queue.repository.map { $0 + ": " } ?? "") + $0 } }
        guard !problems.isEmpty else {
            return Feature(name: name, state: "ready for \(queues.compactMap(\.repository).joined(separator: ", ")).")
        }
        let mayStart = defaults.leadCanStartMergeQueue && !queues.contains { $0.problem == nil }
        return Feature(
            name: name, state: problems.joined(separator: " ") + (mayStart ? " The Lead may start it already, to no effect until then." : ""),
            step: "Space Settings › Board: the repository, its base branch, the checks it requires, the workflow to wait for after a merge. "
                + "Read the last three in the repository and on GitHub, and tell the user what to type."
        )
    }

    private var rights: Feature {
        func may(_ allowed: Bool, _ what: String) -> String { (allowed ? "may " : "may not ") + what }
        let team = defaults.hasTeam ? [
            "the Lead " + may(defaults.leadStartsTasksWithoutAsking, "start tasks without asking"),
            "the Lead " + may(defaults.leadCanStartMergeQueue, "start the merge queue"),
            "tasks " + may(defaults.tasksCanQueuePullRequests, "queue their own pull request"),
        ] : []
        let modes = [
            "Claude Code starts in " + defaults.claudeMode(settings: settings.claudeLaunchMode ?? .default).displayName,
            "Codex in " + defaults.codexMode(settings: settings.codexLaunchMode ?? .default).displayName,
        ]
        return Feature(
            name: "What agents may do alone",
            state: (team + modes).joined(separator: "; ") + ". The user changes these in Space Settings › Lead and Space Settings › Defaults."
        )
    }

    private var cloud: Feature {
        let name = "iPhone and Nirux Cloud"
        guard settings.cloudServer != nil else {
            return Feature(
                name: name, state: "no server.",
                step: "Settings › Nirux Cloud, on a server of their own: its address and Cloudflare token, then Pair iPhone…."
            )
        }
        guard settings.showsAllSpacesInCloud || defaults.showsTasksInCloud else {
            return Feature(
                name: name, state: "a server is set; this space's tasks aren't on it.",
                step: "Space Settings › Defaults › Show tasks in Nirux Cloud. Their titles, status and final messages then go to that server."
            )
        }
        return Feature(
            name: name, state: "a server is set and shows this space's tasks. Settings › Nirux Cloud › Devices lists the paired iPhones, which Nirux "
                + "didn't check."
        )
    }

    private var kept: Feature {
        keptAgents.isEmpty
            ? Feature(name: "Kept agents", state: "none.", step: "⌘P › Promote to Agent… keeps the task on screen as an agent that can wake itself.")
            : Feature(name: "Kept agents", state: "\(keptAgents.joined(separator: ", ")).")
    }

    private var planLimit: Feature {
        let name = "Going on with the other agent at a plan limit"
        let steps = [
            Set(checklist.agents.found).isSuperset(of: [.claude, .codex]) ? nil : "install both Claude Code and Codex",
            settings.showClaudeUsageLimits ? nil : "Settings › Agents › Show plan usage limits in the title bar",
            defaults.continuesAtPlanLimit ? nil : "Space Settings › Defaults › Continue with the other agent at a plan limit (their work then goes to "
                + "the other provider)",
        ].compactMap(\.self)
        guard !steps.isEmpty else { return Feature(name: name, state: "on.") }
        return Feature(
            name: name, state: defaults.continuesAtPlanLimit ? "on, to no effect yet." : "off.", step: steps.joined(separator: ", then ") + "."
        )
    }

    private var rules: Feature {
        hasRules ? Feature(name: "The space's rules", state: "written; every session of the space starts with them.")
            : Feature(name: "The space's rules", state: "none.", step: "Space Settings › Brief: what every session of the space should know.")
    }
}
