import AppKit

// MARK: - Command Palette rows

extension NiruxShellView {
    func columnPaletteActions() -> [PaletteAction] {
        let openBrowser = PaletteAction(
            icon: .symbol("globe"), title: "Open Browser", subtitle: "Open a URL in a new WebView column",
            shortcut: .openBrowser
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
            subtitle: "Test a local app with cookies and storage scoped to this task",
            shortcut: nil
        ) { [weak self] in
            self?.openIsolatedTestBrowser()
        }
        let opening: [PaletteAction] = [openBrowser] + cloudPaletteActions() + [openTestBrowser]
        let openBoard = !showsBoard(inSpace: activeProfileID) ? [] : [
            PaletteAction(
                icon: .symbol("tablecells"), title: "Open Board",
                subtitle: "Branches, agents and pull requests of the current space",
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
                subtitle: "Snap the focused column through width presets",
                shortcut: .cycleWidth
            ) { [weak self] in
                self?.cycleActiveColumnWidth()
            },
            PaletteAction(
                icon: .symbol("chevron.left.forwardslash.chevron.right"), title: "Open Editor",
                subtitle: "Edit files in the current workspace", shortcut: nil
            ) { [weak self] in
                self?.openEditorColumn()
            }
        ] + [openInYourEditorAction()].compactMap { $0 } + openBoard + [
            PaletteAction(
                icon: .symbol("square.stack.3d.up"), title: "Open Product",
                subtitle: "Briefs, sessions and delivery evidence in this space", shortcut: .product
            ) { [weak self] in
                self?.showProductRegister()
            },
            PaletteAction(
                icon: .symbol(Theme.Symbol.branchReview), title: "Review Branch",
                subtitle: "Read the current workspace’s branch on one page", shortcut: nil
            ) { [weak self] in
                self?.openBranchReview(in: self?.activeWorkspace)
            },
            PaletteAction(
                icon: .symbol("magnifyingglass"), title: "Search Workspace", subtitle: "Find text across files in the current workspace",
                shortcut: .searchWorkspace
            ) { [weak self] in
                self?.showWorkspaceSearch()
            },
            PaletteAction(
                icon: .symbol("text.magnifyingglass"), title: "Search Everywhere",
                subtitle: "Find text in every terminal's scrollback and every Claude session's transcript",
                shortcut: .searchEverywhere
            ) { [weak self] in
                self?.showGlobalSearch()
            },
            PaletteAction(
                icon: .symbol("chart.bar.xaxis"), title: "Token Usage",
                subtitle: "Where the agents’ tokens went, by agent, day, task and space", shortcut: .usage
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
                subtitle: "End the Lead’s current session and start a fresh conversation with the space’s launch options", shortcut: nil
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
                subtitle: "Every session of this space, to go back to or resume", shortcut: nil
            ) { [weak self] in
                self?.showSessionHistory()
            }
        ]) + [
            PaletteAction(
                icon: .symbol("tray.and.arrow.down"), title: "Import Conversations…",
                subtitle: "Bring back your recent Claude and Codex conversations and your worktrees as tasks", shortcut: nil
            ) { [weak self] in
                self?.showConversationImport()
            },
            PaletteAction(
                icon: .symbol(Theme.Symbol.projectMemory), title: "Space Memory…",
                subtitle: "What Claude Code remembers about this repository", shortcut: nil
            ) { [weak self] in
                self?.showProjectMemory()
            },
            PaletteAction(
                icon: .symbol("hourglass"), title: "Next Waiting Task",
                subtitle: "Jump to the task blocked on you the longest, then the next",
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
        case 1: return "Start the restored session that hasn't resumed yet"
        case let count: return "Start the \(count) restored sessions that haven't resumed yet"
        }
    }

    func workspacePaletteActions() -> [PaletteAction] {
        [
            PaletteAction(
                icon: .symbol(Theme.Symbol.newWorkspace), title: "New…",
                subtitle: "Start a task on a new branch, or open a shell in this space",
                shortcut: .newWorkspace
            ) { [weak self] in
                self?.showNewPanel()
            },
            PaletteAction(
                icon: .symbol("folder"), title: "Open Worktree",
                subtitle: "Open an existing worktree, or go back to its workspace", shortcut: nil
            ) { [weak self] in
                self?.showWorktreeListPalette()
            },
            PaletteAction(
                icon: .symbol("camera"), title: "Save Checkpoint…",
                subtitle: "Save the current workspace’s tracked changes locally", shortcut: nil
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
                icon: .symbol("checklist"), title: Self.closeFinishedTasksTitle,
                subtitle: "Choose which finished tasks to close in this space", shortcut: nil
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
                icon: .symbol("archivebox"), title: "Show/Hide Archived", subtitle: "Unfold or fold the sidebar's archived list",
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
                subtitle: "Worktree workspaces + open code in the editor, from Claude Code or Codex",
                shortcut: nil
            ) { [weak self] in
                self?.installAgentSkills()
            },
            PaletteAction(
                icon: .symbol("terminal"), title: Self.installNiruxCommandTitle,
                subtitle: "In a terminal, “nirux .” opens its folder in Nirux", shortcut: nil
            ) { [weak self] in
                self?.installNiruxCommand()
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
                icon: .symbol("gearshape"), title: "Open Settings", subtitle: "Agent launch modes, Missions and notifications",
                shortcut: .settings
            ) {
                NSApp.sendAction(#selector(NiruxApp.showSettings(_:)), to: nil, from: nil)
            }
        ]
    }
}
