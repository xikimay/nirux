import AppKit

// MARK: - Command Palette rows

extension NiruxShellView {
    func columnPaletteActions() -> [PaletteAction] {
        let openBrowser = PaletteAction(
            icon: .symbol("globe"), title: "Open Browser", subtitle: "Open a URL in a new column",
            shortcut: .openBrowser, aliases: ["WebView"]
        ) { [weak self] in
            self?.commandPalette?.switchToURLMode()
        }
        // Offered only with a Chromium browser to import from, and not while
        // an import runs.
        let browsers = isImportingCookies ? [] : sideEffects.cookieBrowsers()
        let importCookies = browsers.isEmpty ? [] : [
            PaletteAction(
                icon: .symbol("key"), title: "Import Browser Cookies",
                subtitle: "From " + browsers.map(\.rawValue).joined(separator: ", "), shortcut: nil
            ) { [weak self] in
                self?.importBrowserCookies()
            }
        ]
        let openTestBrowser = PaletteAction(
            icon: .symbol(Theme.Symbol.testBrowser), title: "Open Isolated Test Browser",
            subtitle: "Local app · Cookies and storage isolated to this task",
            shortcut: nil
        ) { [weak self] in
            self?.openIsolatedTestBrowser()
        }
        let opening: [PaletteAction] = [openBrowser] + cloudPaletteActions() + [openTestBrowser]
        let openBoard = !showsBoard(inSpace: activeProfileID) ? [] : [
            PaletteAction(
                icon: .symbol("tablecells"), title: "Open Board",
                subtitle: "Branches, agents and pull requests",
                shortcut: .board
            ) { [weak self] in
                self?.openProjectBoard()
            }
        ]
        return opening + importCookies + [
            PaletteAction(
                icon: .symbol("terminal"), title: "New Terminal", subtitle: "Open a new terminal column",
                shortcut: .newTerminal
            ) { [weak self] in
                self?.addColumn()
            },
            PaletteAction(
                icon: .symbol("arrow.left.and.right"), title: "Resize Column (Cycle Width)",
                subtitle: "Cycle through preset widths",
                shortcut: .cycleWidth, aliases: ["Snap the focused column through width presets"]
            ) { [weak self] in
                self?.cycleActiveColumnWidth()
            },
            PaletteAction(
                icon: .symbol("chevron.left.forwardslash.chevron.right"), title: "Open Editor",
                subtitle: "Edit workspace files", shortcut: nil
            ) { [weak self] in
                self?.openEditorColumn()
            }
        ] + [openInYourEditorAction()].compactMap { $0 } + openBoard + [
            PaletteAction(
                icon: .symbol("square.stack.3d.up"), title: "Open Product",
                subtitle: "Briefs, sessions and delivery evidence", shortcut: .product
            ) { [weak self] in
                self?.showProductRegister()
            },
            PaletteAction(
                icon: .symbol(Theme.Symbol.knowledge), title: "Open Knowledge",
                subtitle: "What this space’s agents know, and the bricks to validate", shortcut: .knowledge, aliases: ["Bricks"]
            ) { [weak self] in
                self?.showKnowledge()
            },
            PaletteAction(
                icon: .symbol("arrow.triangle.pull"), title: "Session Pull Requests…",
                subtitle: "Open or link a pull request", shortcut: nil, aliases: ["PR", "GitHub"]
            ) { [weak self] in
                if let workspace = self?.activeWorkspace { self?.showSessionPullRequests(workspace) }
            },
            PaletteAction(
                icon: .symbol(Theme.Symbol.branchReview), title: "Review Branch",
                subtitle: "Changes on this branch", shortcut: nil
            ) { [weak self] in
                self?.openBranchReview(in: self?.activeWorkspace)
            },
            PaletteAction(
                icon: .symbol("magnifyingglass"), title: "Search Workspace", subtitle: "Search files in this workspace",
                shortcut: .searchWorkspace, aliases: ["Find text across files in the current workspace"]
            ) { [weak self] in
                self?.showWorkspaceSearch()
            },
            PaletteAction(
                icon: .symbol("text.magnifyingglass"), title: "Search Everywhere",
                subtitle: "Terminal scrollback and Claude session transcripts",
                shortcut: .searchEverywhere, aliases: ["Find text in every terminal's scrollback and every Claude session's transcript"]
            ) { [weak self] in
                self?.showGlobalSearch()
            },
            PaletteAction(
                icon: .symbol("chart.bar.xaxis"), title: "Token Usage",
                subtitle: "By agent, day, task and space", shortcut: .usage
            ) { [weak self] in
                self?.showUsageWindow()
            },
            PaletteAction(
                icon: .symbol("sparkles"), title: "What’s New", subtitle: "What the nightlies brought, by build", shortcut: nil,
                // A typed ' never matches ’.
                ranking: PaletteRanking.Candidate(
                    title: "What’s New", keys: ["What's New", "What the nightlies brought, by build", "changelog", "release notes"]
                )
            ) { [weak self] in
                self?.showWhatsNewWindow()
            },
            PaletteAction(
                icon: .symbol("plus.forwardslash.minus"), title: "Toggle Editor Diff", subtitle: "Show the diff for the active editor file",
                shortcut: .toggleEditorDiff
            ) { [weak self] in
                self?.toggleEditorDiff()
            },
            PaletteAction(
                icon: .symbol("ladybug"), title: "Toggle Web Inspector", subtitle: "Inspect the focused browser column",
                shortcut: .webInspector
            ) { [weak self] in
                self?.toggleDevTools()
            }
        ]
    }

    func agentPaletteActions() -> [PaletteAction] {
        let restartLead = leadWorkspace(inSpace: activeProfileID) == nil ? [] : [
            PaletteAction(
                icon: .agent(.claude), title: Self.restartLeadTitle,
                subtitle: "End this session and restart the Lead with this space’s launch options", shortcut: nil
            ) { [weak self] in
                guard let self else { return }
                self.requestRestartLead(spaceID: self.activeProfileID)
            }
        ]
        let promote = activeWorkspace.flatMap { offersLeadPromotion($0) ? $0 : nil }.map { task in
            [PaletteAction(
                icon: .agent(.claude), title: Self.promoteToLeadTitle,
                subtitle: "Make “\(task.title)”’s conversation the space’s Lead, in the space’s checkout", shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.requestLeadPromotion(of: task)
            }]
        } ?? []
        return restartLead + promote + residentPaletteActions() + CodingAgent.launchable.map { agent in
            PaletteAction(
                icon: .agent(agent), title: "Open \(agent.productName)",
                subtitle: "Launch \(agent.fullName) in a new terminal", shortcut: nil
            ) { [weak self] in
                self?.openAgent(agent)
            }
        } + (!hasSessionHistory(inSpace: activeProfileID) ? [] : [
            PaletteAction(
                icon: .symbol(Theme.Symbol.sessionHistory), title: "Session History…",
                subtitle: "Open or resume a session in this space", shortcut: nil
            ) { [weak self] in
                self?.showSessionHistory()
            }
        ]) + [
            PaletteAction(
                icon: .symbol("tray.and.arrow.down"), title: "Import Conversations…",
                subtitle: "Restore Claude, Codex and worktrees as tasks", shortcut: nil
            ) { [weak self] in
                self?.showConversationImport()
            },
            PaletteAction(
                icon: .symbol(Theme.Symbol.projectMemory), title: "Space Memory…",
                subtitle: "Brief rules, team files and Claude Code notes", shortcut: nil,
                aliases: ["What Claude Code remembers about this repository", "Space Settings Memory"]
            ) { [weak self] in
                self?.showProjectMemory()
            },
            PaletteAction(
                icon: .symbol("hourglass"), title: "Next Waiting Task",
                subtitle: "Longest wait first",
                shortcut: .nextWaitingAgent
            ) { [weak self] in
                self?.jumpToNextWaitingAgent()
            },
            PaletteAction(
                icon: .symbol("playpause"), title: "Resume All Sessions", subtitle: resumeAllAgentsSubtitle(), shortcut: nil
            ) { [weak self] in
                if self?.resumeAllDeferredAgents() != true { NSSound.beep() }
            }
        ]
    }

    private func resumeAllAgentsSubtitle() -> String {
        switch deferredAgentCount {
        case 0: return "Every restored session is running"
        case 1: return "Resume one restored session"
        case let count: return "Resume \(count) restored sessions"
        }
    }

    func workspacePaletteActions() -> [PaletteAction] {
        [
            PaletteAction(
                icon: .symbol(Theme.Symbol.newWorkspace), title: "New…",
                subtitle: "New task branch or shell in this space",
                shortcut: .newWorkspace
            ) { [weak self] in
                self?.showNewPanel()
            },
            PaletteAction(
                icon: .symbol("bubble.left.and.bubble.right"), title: Self.newSquadTitle,
                subtitle: "Agents with a role each, who talk to each other", shortcut: nil, aliases: ["Team of agents", "Group of agents"]
            ) { [weak self] in
                self?.showNewSquadSheet()
            },
            PaletteAction(
                icon: .symbol("folder"), title: "Open Worktree",
                subtitle: "Open an existing worktree or its workspace", shortcut: nil
            ) { [weak self] in
                self?.showWorktreeListPalette()
            },
            PaletteAction(
                icon: .symbol("camera"), title: "Save Checkpoint…",
                subtitle: "Save tracked changes locally", shortcut: nil
            ) { [weak self] in
                self?.requestCheckpoint(in: self?.activeWorkspace)
            },
            PaletteAction(
                icon: .symbol("clock"), title: "Checkpoints…",
                subtitle: "View saved checkpoints for this workspace", shortcut: nil
            ) { [weak self] in
                self?.showCheckpoints(in: self?.activeWorkspace)
            },
            PaletteAction(
                icon: .symbol("checkmark.bubble"), title: Self.agreementsTitle,
                subtitle: "Merges, starts and cleanups in this space, and what you said before each", shortcut: nil,
                aliases: ["Agreements", "Merges without my yes", "Tasks started without my yes", "Cleanups without my yes"]
            ) { [weak self] in
                self?.showAgreements()
            },
            PaletteAction(
                icon: .symbol("checklist"), title: Self.closeFinishedTasksTitle,
                subtitle: "Choose finished tasks to close", shortcut: nil
            ) { [weak self] in
                self?.closeFinishedTasks()
            },
            PaletteAction(
                icon: .symbol("trash"), title: "Clean Up Merged Worktrees…",
                subtitle: "Delete worktrees and local branches whose pull request is merged",
                shortcut: nil
            ) { [weak self] in
                self?.showWorktreeCleanupPanel()
            },
            PaletteAction(
                icon: .symbol("sidebar.left"), title: "Show/Hide Sidebar", subtitle: "Toggle the workspace sidebar",
                shortcut: .toggleSidebar
            ) { [weak self] in
                self?.toggleSidebar()
            },
            PaletteAction(
                icon: .symbol("archivebox"), title: "Show/Hide Archived", subtitle: "Archived tasks in the sidebar",
                shortcut: nil
            ) { [weak self] in
                self?.toggleArchivedTasks()
            },
            PaletteAction(
                icon: .symbol("pencil"), title: Self.renameTitle(isAgent: activeWorkspace?.isResident == true),
                subtitle: "Change the name of the current \(activeWorkspace?.isResident == true ? "agent" : "workspace")", shortcut: nil
            ) { [weak self] in
                self?.showRenamePanel()
            },
            PaletteAction(
                icon: .symbol("puzzlepiece.extension"),
                title: "Install Skills",
                subtitle: "Worktrees and editor links for Claude Code and Codex",
                shortcut: nil
            ) { [weak self] in
                self?.installAgentSkills()
            },
            PaletteAction(
                icon: .symbol("terminal"), title: Self.installNiruxCommandTitle,
                subtitle: "Open the current folder with “nirux .”", shortcut: nil
            ) { [weak self] in
                self?.installNiruxCommand()
            },
            PaletteAction(
                icon: .symbol("wand.and.stars"), title: TaskSuggestion.setUpNirux.title,
                subtitle: "An agent reads what this space has set up and walks you through the rest", shortcut: nil,
                aliases: ["Configure Nirux", "Configure GitHub, the Lead, the merge queue, the iPhone"]
            ) { [weak self] in
                self?.setUpNirux()
            },
            PaletteAction(
                icon: .symbol("checklist"),
                title: "Show Getting Started",
                subtitle: "Checklist: agent CLIs, skills, status hooks and shortcuts",
                shortcut: nil
            ) { [weak self] in
                self?.showOnboardingChecklist()
            },
            PaletteAction(
                icon: .symbol(SpaceSettingsSection.Tab.brief.symbol), title: "Space Brief…",
                subtitle: "Instructions for new Claude and Codex sessions", shortcut: nil,
                aliases: ["Space Settings Brief", "Edit brief.md"]
            ) { [weak self] in
                guard let self else { return }
                showSpaceSettings(profileID: activeProfileID, tab: .brief)
            },
            PaletteAction(
                icon: .symbol(SpaceSettingsSection.Tab.templates.symbol), title: "Task Templates…",
                subtitle: "Edit templates for New Task in this space", shortcut: nil,
                aliases: ["Space Settings Templates", "Edit task-templates.md"]
            ) { [weak self] in
                guard let self else { return }
                showSpaceSettings(profileID: activeProfileID, tab: .templates)
            },
            PaletteAction(
                icon: .symbol("slider.horizontal.3"), title: "Space Defaults…",
                subtitle: "Agents, task budget and sharing", shortcut: nil,
                aliases: [
                    "Space Settings Defaults", "Environment variables",
                    "Follow up on pull requests", "Show tasks in Nirux Cloud", "Show agent profiles on iPhone",
                    "Show a read-only Lead card on iPhone", "Share the Lead conversation with one iPhone", "Share Lead thread…"
                ]
            ) { [weak self] in
                guard let self else { return }
                showSpaceSettings(profileID: activeProfileID, tab: .defaults)
            },
            PaletteAction(
                icon: .symbol("gearshape"), title: "Open Settings", subtitle: "Agents, alerts and appearance",
                shortcut: .settings, aliases: [
                    "Agent launch modes, Missions and notifications", "Keep Mac awake",
                    "Claude Code permissions", "Animate the interface", "Terminal opacity", "Usage limits",
                    "Nirux Cloud settings", "Pair iPhone", "Devices", "Service token", "Smarter alerts with Sonnet",
                    "Use Sonnet for alerts and task status", "Summarize missed updates", "Warn about usage limits",
                    "Resume agents on launch", "Open files in", "Keep Mac awake for pull request checks"
                ]
            ) {
                NSApp.sendAction(#selector(NiruxApp.showSettings(_:)), to: nil, from: nil)
            }
        ]
    }
}
