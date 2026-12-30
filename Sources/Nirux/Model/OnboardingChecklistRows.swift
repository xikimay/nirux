import Foundation

/// What the checklist card asks its owner to do.
enum OnboardingChecklistAction: Equatable, Sendable {
    case installSkills
    /// Runs the installer in a terminal.
    case install(OnboardingInstaller)
    case setUpNirux
    case checkAgain
    case close
}

/// What an Install button runs in a Nirux terminal: the documented
/// installer that needs nothing preinstalled (Claude Code's native one) or
/// only Homebrew, then the agent itself, to sign in. The project links
/// cover the other methods (npm needs Node.js).
enum OnboardingInstaller: String, CaseIterable, Sendable {
    case claude
    case codex
    case commandLineTools
    /// The GitHub CLI where Nirux looks for it (`GitHub.CLI.candidates`),
    /// installed first when it isn't there.
    case gitHub

    /// `environment`: Nirux's own.
    func command(environment: [String: String]) -> String {
        switch self {
        // Where the native installer puts it, before PATH has it; nothing
        // after a failed download.
        case .claude:
            "curl -fsSL https://claude.ai/install.sh | bash && [ -x ~/.local/bin/claude ] && ~/.local/bin/claude"
        case .codex: "brew install --cask codex && codex"
        case .commandLineTools: "xcode-select --install"
        // A variable the shell's startup files alone set would sign in where
        // Nirux doesn't look, or refuse to.
        case .gitHub:
            "[ -x /opt/homebrew/bin/gh ] || [ -x /usr/local/bin/gh ] || brew install gh && env "
                + ["GH_TOKEN", "GITHUB_TOKEN", "GH_CONFIG_DIR", "XDG_CONFIG_HOME"].filter { environment[$0] == nil }.map { "-u \($0) " }.joined()
                + "gh auth login --hostname github.com"
        }
    }

    /// The agent that starts once installed.
    var agent: CodingAgent? {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .commandLineTools, .gitHub: nil
        }
    }

    /// Its terminal's workspace.
    var title: String {
        switch self {
        case .claude, .codex: agent?.productName ?? rawValue
        case .commandLineTools: "Command line tools"
        case .gitHub: "GitHub"
        }
    }
}

/// One step of the checklist as the card renders it. Kept free of AppKit so
/// the wording and the offered controls are unit-testable.
struct OnboardingChecklistRow: Equatable {
    enum Mark: Equatable {
        case done
        case todo
        /// Not done, and nothing waits for it.
        case off
    }

    enum Control: Equatable {
        /// Filled button.
        case button(String, OnboardingChecklistAction)
        /// Link-styled action.
        case action(String, OnboardingChecklistAction)
        /// Opens in the default browser.
        case link(String, URL)
    }

    let mark: Mark
    let title: String
    let detail: String?
    let controls: [Control]
}

extension OnboardingChecklist {
    static let claudeProjectURL = URL(string: "https://github.com/anthropics/claude-code")!
    static let codexProjectURL = URL(string: "https://github.com/openai/codex")!
    static let homebrewURL = URL(string: "https://brew.sh")!
    static let hooksDocumentationURL = URL(string: "https://github.com/xikimay/nirux#agent-status-hooks")!

    var rows: [OnboardingChecklistRow] { [agentRow] + [commandLineToolsRow, setUpRow].compactMap(\.self) + [gitHubRow, skillsRow, hooksRow] }

    /// Once there is an agent to do it.
    var setUpRow: OnboardingChecklistRow? {
        guard agents.anyFound else { return nil }
        return OnboardingChecklistRow(
            mark: .off, title: "Set Up Nirux",
            detail: "Optional. Your agent reads what this space has set up and walks you through the rest: GitHub, the Lead, merges, the iPhone.",
            controls: [.button("Set Up", .setUpNirux)]
        )
    }

    var agentRow: OnboardingChecklistRow {
        switch (agents.claudePath, agents.codexPath) {
        case (.some, .some):
            return OnboardingChecklistRow(
                mark: .done, title: "Claude Code and Codex found",
                detail: "⌘P › Open Claude Code or Open Codex", controls: []
            )
        case (.some(let path), nil):
            // The path shows where the lookup looked, since it can't run the
            // shell's startup files (see AgentCLILocator).
            return OnboardingChecklistRow(
                mark: .done, title: "Claude Code found",
                detail: "At \(path.abbreviatedPath(maxComponents: 8)). Start it from ⌘P → Open Claude Code.",
                controls: []
            )
        case (nil, .some(let path)):
            return OnboardingChecklistRow(
                mark: .done, title: "Codex found",
                detail: "At \(path.abbreviatedPath(maxComponents: 8)). Start it from ⌘P → Open Codex.",
                controls: []
            )
        case (nil, nil):
            if let path = agents.agyPath ?? agents.grokPath {
                let agent: CodingAgent = agents.agyPath == nil ? .grok : .agy
                return OnboardingChecklistRow(
                    mark: .done, title: "\(agent.productName) found",
                    detail: "At \(path.abbreviatedPath(maxComponents: 8)). Start it from ⌘P → Open \(agent.productName).",
                    controls: []
                )
            }
            // Codex installs with Homebrew; without it, its link says how.
            let installs: [OnboardingChecklistRow.Control] = [.button("Install Claude Code", .install(.claude))]
                + (tools.homebrew ? [.button("Install Codex", .install(.codex))] : [])
            return OnboardingChecklistRow(
                mark: .todo, title: "Install Claude Code or Codex",
                detail: "No agent found. Install runs the official installer in a separate workspace, then opens the agent for "
                    + "sign-in. Already installed? Close this checklist.",
                controls: installs + [
                    .link("Claude Code ↗", Self.claudeProjectURL),
                    .link("Codex ↗", Self.codexProjectURL),
                    .action("Check again", .checkAgain)
                ]
            )
        }
    }

    /// Only while git is missing: macOS's own dialog installs it.
    var commandLineToolsRow: OnboardingChecklistRow? {
        guard !tools.commandLineTools else { return nil }
        return OnboardingChecklistRow(
            mark: .todo, title: "Install Apple's command line tools",
            detail: "Includes Git for tasks. macOS asks before installing.",
            controls: [.button("Install Tools", .install(.commandLineTools)), .action("Check again", .checkAgain)]
        )
    }

    var gitHubRow: OnboardingChecklistRow {
        let purpose = "Nirux shows your pull requests and their checks."
        switch tools.gitHub {
        case .signedIn:
            return OnboardingChecklistRow(mark: .done, title: "GitHub account found", detail: purpose, controls: [])
        case .signedOut:
            return OnboardingChecklistRow(
                mark: .off, title: "Sign in to GitHub", detail: "Optional. \(purpose) Sign In runs gh auth login in a terminal.",
                controls: [.button("Sign In", .install(.gitHub))]
            )
        case .missing(let canInstall):
            return OnboardingChecklistRow(
                mark: .off, title: "Connect GitHub",
                detail: "Optional. \(purpose) " + (canInstall ? "Connect installs the GitHub CLI in a terminal, then signs you in."
                    : "It needs the GitHub CLI, from Homebrew."),
                controls: [canInstall ? .button("Connect", .install(.gitHub)) : .link("Homebrew ↗", Self.homebrewURL)]
            )
        }
    }

    var skillsRow: OnboardingChecklistRow {
        let purpose = "Agents can open worktrees and show code in the editor."
        switch skills {
        case .installed:
            return OnboardingChecklistRow(
                mark: .done, title: "Skills installed", detail: purpose, controls: []
            )
        case .missing:
            return OnboardingChecklistRow(
                mark: .todo, title: "Install Skills", detail: purpose,
                controls: [.button("Install", .installSkills)]
            )
        case .outdated:
            return OnboardingChecklistRow(
                mark: .todo, title: "Update Skills",
                detail: "Installed skills differ. Update replaces them.",
                controls: [.button("Update", .installSkills)]
            )
        }
    }

    var hooksRow: OnboardingChecklistRow {
        let files = "~/.claude/settings.json and ~/.codex/config.toml"
        let learnMore = OnboardingChecklistRow.Control.link("How status hooks work ↗", Self.hooksDocumentationURL)
        if !hooks.anyInstalled, hooks.installsHooks, hooks.waitsForFirstAgent {
            return OnboardingChecklistRow(
                mark: .off, title: "Status hooks on first launch",
                detail: "Starting your first agent adds status hooks to \(files).",
                controls: [learnMore]
            )
        }
        guard hooks.anyInstalled else {
            return OnboardingChecklistRow(
                mark: .off,
                title: hooks.installsHooks ? "Status hooks not installed" : "Status hooks off in this build",
                detail: hooks.installsHooks
                    ? "Nirux couldn't add them to \(files), so agent status is estimated from terminal output."
                    : "This build leaves \(files) untouched (development build or NIRUX_SKIP_HOOK_INSTALL).",
                controls: [learnMore]
            )
        }
        let title: String
        if hooks.claude && hooks.codex {
            title = "Status hooks installed"
        } else {
            title = hooks.claude ? "Status hooks installed for Claude Code" : "Status hooks installed for Codex"
        }
        return OnboardingChecklistRow(
            mark: .done, title: title,
            detail: "Agent status uses hooks in \(files).",
            controls: [learnMore]
        )
    }

    /// Chords the card teaches, in display order.
    static let shortcuts: [(key: String, label: String)] = [
        (NiruxShortcuts.commandPalette.chord.display, "palette"),
        (NiruxShortcuts.newTerminal.chord.display, "terminal"),
        (NiruxShortcuts.newWorkspace.chord.display, "task")
    ]
}
