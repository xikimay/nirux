import AppKit

// MARK: - Settings window

/// Nirux's panes of the Settings window (`SettingsWindow`): the essentials
/// ⌘, opens on, then General, Appearance, Agents, Notifications, Nirux
/// Cloud. Every control applies at once — no Save or Cancel — except Nirux
/// Cloud's, which Connect saves. Each change writes only its own setting
/// (the essentials' Sonnet checkbox, its two), so opening Settings, or touching one
/// control, never saves another value nobody chose. A failed write puts the
/// control back.
extension NiruxApp {
    private static let settingsWriteFailure = "Could not write the settings file. Check the disk and try again."

    /// ⌘,: the Settings window, on the essentials (an open one keeps its pane).
    @objc func showSettings(_ sender: Any?) {
        if shell == nil, standaloneSettings == nil {
            let standalone = SettingsWindow()
            wireSettings(standalone)
            standaloneSettings = standalone
        }
        settingsController?.show()
    }

    @objc func showCloudSettings(_ sender: Any?) {
        showSettings(nil)
        settingsController?.show(.app("cloud"))
    }

    /// ⌘P › Pair iPhone…: Settings › Nirux Cloud, with the pairing sheet over it.
    @objc func showAddDevice(_ sender: Any?) {
        showCloudSettings(nil)
        settingsCloudPane?.devices?.addDevice()
    }

    /// The window Settings shows in: the app's own while it is open, else
    /// the shell's (the space's panes come from it), else the app's own.
    var settingsController: SettingsWindow? {
        if let standalone = standaloneSettings, standalone.panel != nil { return standalone }
        return shell?.settingsWindow ?? standaloneSettings
    }

    /// The Settings window's panel while it shows.
    var settingsPanel: NSPanel? { settingsController?.panel }

    /// The app's panes, built each time the window opens, and what closing
    /// drops.
    func wireSettings(_ settings: SettingsWindow) {
        settings.makeAppPanes = { [weak self] in self?.settingsAppPanes() ?? [] }
        settings.makeEssentials = { [weak self] in self?.essentialsPane() ?? NSView() }
        settings.onAppClose = { [weak self] in self?.clearSettingsWindowReferences() }
    }

    func settingsAppPanes() -> [SettingsWindow.AppPane] {
        [
            SettingsWindow.AppPane(id: "general", title: "General", symbol: "gearshape", view: generalPane()),
            SettingsWindow.AppPane(id: "appearance", title: "Appearance", symbol: "circle.lefthalf.filled", view: appearancePane()),
            SettingsWindow.AppPane(id: "agents", title: "Agents", symbol: "sparkles", view: agentsPane()),
            SettingsWindow.AppPane(id: "notifications", title: "Notifications", symbol: "bell", view: notificationsPane()),
            SettingsWindow.AppPane(id: "cloud", title: "Nirux Cloud", symbol: "cloud", view: cloudPane())
        ]
    }

    // MARK: - Panes

    /// The few settings ⌘, opens on, then All Settings…: what Claude Code
    /// may do, where files open, the Mac's sleep, what goes to a model, the
    /// window's look. Each is the same setting as in the panes behind.
    private func essentialsPane() -> NSView {
        let keepAwake = keepAwakeCheckbox()
        let nameTasks = taskNamesCheckbox()
        let turnReading = SettingsForm.checkbox(
            "Use Sonnet for alerts and task status", target: self, action: #selector(settingsTurnReadingChanged(_:))
        )
        // Mixed: one of the two options behind it is on.
        turnReading.allowsMixedState = true
        turnReading.state = Self.turnReadingState(PersistedSettings.effective(Persistence.load()?.settings))
        settingsTurnReadingCheckbox = turnReading
        let allSettings = NSButton(title: "All Settings…", target: self, action: #selector(settingsShowAll(_:)))
        allSettings.bezelStyle = .rounded

        return SettingsForm.pane([
            [
                SettingsForm.row("Claude Code permissions", claudeLaunchModePopup()),
                SettingsForm.row("Open files in", openFilesInPopup())
            ],
            [
                keepAwake,
                nameTasks,
                SettingsForm.hint(
                    "Start sends your task description to Haiku on your Claude subscription for a title and goal.",
                    under: nameTasks
                ),
                turnReading,
                SettingsForm.hint(
                    PersistedSettings.turnReadingText,
                    under: turnReading
                )
            ],
            [SettingsForm.header("Window"), transparencyPicker(summary: nil)],
            [allSettings]
        ])
    }

    /// Both options of Sonnet reading turn ends as one checkbox's state.
    static func turnReadingState(_ settings: PersistedSettings) -> NSControl.StateValue {
        switch (settings.alertOnlyWhenClaudeAsks, settings.showTurnStatus) {
        case (true, true): return .on
        case (false, false): return .off
        default: return .mixed
        }
    }

    private func keepAwakeCheckbox() -> NSButton {
        let keepAwake = SettingsForm.checkbox(
            "Keep Mac awake while agents work or a merge queue runs",
            target: self, action: #selector(settingsKeepAwakeChanged(_:))
        )
        keepAwake.state = NiruxShellView.currentKeepMacAwakeEnabled() ? .on : .off
        settingsKeepAwakeCheckbox = keepAwake
        return keepAwake
    }

    private func taskNamesCheckbox() -> NSButton {
        let nameTasks = SettingsForm.checkbox(
            "Name new tasks with Claude Haiku", target: self, action: #selector(settingsGenerateTaskNamesChanged(_:))
        )
        nameTasks.state = PersistedSettings.effective(Persistence.load()?.settings).generateTaskNames ? .on : .off
        settingsTaskNamesCheckbox = nameTasks
        return nameTasks
    }

    /// Nirux's editor, then the user's editors installed, then the one
    /// picked if it has gone since (shown as such, not as Nirux's); "" is
    /// Nirux's.
    private func openFilesInPopup() -> NSPopUpButton {
        let openFilesIn = SettingsForm.popup(target: self, action: #selector(settingsOpenFilesInChanged(_:)))
        let installed = shell?.installedEditors ?? []
        let picked = shell?.chosenEditor
        let offered = [("Nirux", "")] + installed.map { ($0.name, $0.bundleID) }
            + (picked.map { installed.contains($0) ? [] : [($0.name + " (not installed)", $0.bundleID)] } ?? [])
        for (title, bundleID) in offered {
            openFilesIn.addItem(withTitle: title)
            openFilesIn.lastItem?.representedObject = bundleID
        }
        SettingsForm.select(picked?.bundleID ?? "", in: openFilesIn)
        settingsOpenFilesInPopup = openFilesIn
        return openFilesIn
    }

    /// The mode a launch would actually use, saved or not.
    private func claudeLaunchModePopup() -> NSPopUpButton {
        let claudeMode = SettingsForm.popup(target: self, action: #selector(settingsClaudeLaunchModeChanged(_:)))
        let launchMode = NiruxShellView.currentClaudeLaunchMode()
        for mode in ClaudeLaunchMode.choices(keeping: launchMode) {
            claudeMode.addItem(withTitle: mode.displayName)
            claudeMode.lastItem?.representedObject = mode.rawValue
        }
        SettingsForm.select(launchMode.rawValue, in: claudeMode)
        claudeMode.setAccessibilityLabel("Claude Code launch mode")
        settingsLaunchModePopup = claudeMode
        return claudeMode
    }

    /// The interface's transparency; `summary` says the level picked.
    private func transparencyPicker(summary: TransparencySummary?) -> TransparencyPicker {
        let picker = TransparencyPicker(selection: shell?.interfaceTransparency ?? NiruxShellView.currentInterfaceTransparency())
        picker.onPick = { [weak self, weak picker, weak summary] level, previous in
            guard let self else { return }
            summary?.show(level)
            let putBack = {
                picker?.show(previous)
                summary?.show(previous)
            }
            guard self.saveSetting(revert: putBack, { $0.interfaceTransparency = level }) else { return }
            self.shell?.interfaceTransparency = level
        }
        settingsTransparencyPicker = picker
        return picker
    }

    private func generalPane() -> NSView {
        let keepAwake = keepAwakeCheckbox()
        let keepAwakeForChecks = SettingsForm.checkbox(
            "Keep Mac awake for pull request checks when plugged in",
            target: self, action: #selector(settingsKeepAwakeForChecksChanged(_:))
        )
        keepAwakeForChecks.state = NiruxShellView.currentKeepMacAwakeForChecksEnabled() ? .on : .off

        let resume = SettingsForm.popup(target: self, action: #selector(settingsAgentResumeChanged(_:)))
        for choice in AgentResumeOnLaunch.allCases {
            resume.addItem(withTitle: choice.displayName)
            resume.lastItem?.representedObject = choice.rawValue
        }
        SettingsForm.select(NiruxShellView.currentAgentResumeOnLaunch().rawValue, in: resume)
        settingsAgentResumePopup = resume

        let openFilesIn = openFilesInPopup()
        let nameTasks = taskNamesCheckbox()
        let tasksFolder = NSTextField(labelWithString: settingsTasksFolderText())
        tasksFolder.lineBreakMode = .byTruncatingMiddle
        tasksFolder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        settingsTasksFolderLabel = tasksFolder
        let changeTasksFolder = NSButton(title: "Change…", target: self, action: #selector(settingsChangeTasksFolder(_:)))
        changeTasksFolder.bezelStyle = .rounded
        changeTasksFolder.setAccessibilityLabel("Change the folder of tasks without a repository")
        let tasksFolderControl = NSStackView(views: [tasksFolder, changeTasksFolder])
        tasksFolderControl.orientation = .horizontal
        tasksFolderControl.alignment = .firstBaseline
        tasksFolderControl.spacing = 8

        let sleep = "Idle sleep resumes one minute after work stops. The display can sleep. Closing the lid still "
            + "puts your Mac to sleep outside clamshell mode."
        let checks = "Only checks Nirux follows count. Sleep delays follow-ups, merge waits and Lead actions."
        keepAwake.setAccessibilityLabel(keepAwake.title)
        keepAwake.title = "While agents work or a merge queue runs"
        keepAwake.setAccessibilityHelp(sleep)
        keepAwakeForChecks.setAccessibilityLabel(keepAwakeForChecks.title)
        keepAwakeForChecks.title = "During pull request checks when plugged in"
        keepAwakeForChecks.setAccessibilityHelp(checks)
        return SettingsForm.pane([
            [
                SettingsForm.header("Tasks"),
                nameTasks,
                SettingsForm.hint(
                    "Start sends your description to Haiku on your Claude subscription for an English title and goal. "
                        + "Edit the branch or folder name to skip Haiku.", under: nameTasks
                ),
                SettingsForm.row("Tasks without a repository", tasksFolderControl),
                SettingsForm.hint("Closing a task yourself keeps its folder. The Lead can move it to Trash on close.")
            ],
            [
                SettingsForm.row("Open files in", openFilesIn, help:
                    "⌘-click a terminal link to open the file at that line. Choose an installed editor to open workspace "
                        + "folders with ⌘P too. Other files open in Nirux."
                ),
                SettingsForm.row("Resume agents on launch", resume, help:
                    "Claude and Codex resume when visible or when you click Resume. Resume All Sessions starts the rest. "
                        + "All at once starts every agent with the window."
                )
            ],
            [
                SettingsForm.header("Keep Mac awake", help: sleep + "\n\n" + checks),
                keepAwake,
                keepAwakeForChecks
            ]
        ])
    }

    /// How Nirux looks and moves: the interface's transparency, the
    /// animations.
    private func appearancePane() -> NSView {
        let summary = TransparencySummary(level: shell?.interfaceTransparency ?? NiruxShellView.currentInterfaceTransparency())
        summary.onResize = { [weak self] in self?.settingsController?.fitToContent() }
        let picker = transparencyPicker(summary: summary)

        let opacity = shell?.terminalOpacity ?? Persistence.load()?.settings?.terminalOpacity ?? 1
        let slider = NSSlider(
            value: opacity * 100, minValue: TerminalOpacity.range.lowerBound * 100, maxValue: 100,
            target: self, action: #selector(settingsTerminalOpacityChanged(_:))
        )
        slider.numberOfTickMarks = Int((1 - TerminalOpacity.range.lowerBound) / TerminalOpacity.step) + 1
        slider.allowsTickMarkValuesOnly = true
        slider.setAccessibilityLabel("Terminal background opacity")
        let percent = NSTextField(labelWithString: Self.percent(opacity))
        let terminalsNote = TransparencySummary(text:
            "Below 100%, terminals blur the desktop independently of the interface. Nirux respects Ghostty’s "
                + "minimum contrast and ignores background-opacity."
        )
        terminalsNote.onResize = { [weak self] in self?.settingsController?.fitToContent() }
        percent.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        settingsTerminalOpacitySlider = slider
        settingsTerminalOpacityLabel = percent
        let opacityControl = NSStackView(views: [slider, percent])
        opacityControl.orientation = .horizontal
        opacityControl.spacing = Theme.Space.sm

        let animations = SettingsForm.checkbox(
            "Animate the interface", target: self, action: #selector(settingsAnimationsChanged(_:))
        )
        animations.state = NiruxShellView.currentAnimatesInterface() ? .on : .off
        settingsAnimationsCheckbox = animations

        return SettingsForm.pane([
            [SettingsForm.header("Interface"), picker, summary],
            [
                SettingsForm.header("Terminals"),
                SettingsForm.row("Background", opacityControl),
                terminalsNote
            ],
            [
                animations,
                SettingsForm.hint(
                    "Green means working, amber means waiting for you. Reduce Motion keeps colors still.",
                    under: animations
                )
            ]
        ])
    }

    private func agentsPane() -> NSView {
        let claudeMode = claudeLaunchModePopup()

        let noFlicker = SettingsForm.checkbox(
            "No-flicker mode in Claude Code", target: self, action: #selector(settingsNoFlickerChanged(_:))
        )
        noFlicker.state = Persistence.load()?.settings?.claudeNoFlicker != false ? .on : .off
        noFlicker.toolTip = "Sets CLAUDE_CODE_NO_FLICKER=1 for Claude Code."
        noFlicker.setAccessibilityHelp(noFlicker.toolTip)
        settingsNoFlickerCheckbox = noFlicker

        let usageLimits = SettingsForm.checkbox(
            "Show plan usage limits in the title bar", target: self, action: #selector(settingsUsageLimitsChanged(_:))
        )
        usageLimits.state = Self.currentShowClaudeUsageLimits() ? .on : .off
        usageLimits.toolTip = "Remaining plan quota from Claude Code, Codex, and Antigravity. Antigravity checks /usage every five minutes."
        settingsUsageLimitsCheckbox = usageLimits

        let codexMode = SettingsForm.popup(target: self, action: #selector(settingsCodexLaunchModeChanged(_:)))
        for mode in CodexLaunchMode.allCases {
            codexMode.addItem(withTitle: mode.displayName)
            codexMode.lastItem?.representedObject = mode.rawValue
        }
        SettingsForm.select(NiruxShellView.currentCodexLaunchMode().rawValue, in: codexMode)
        codexMode.setAccessibilityLabel("Codex launch mode")
        settingsCodexLaunchModePopup = codexMode

        let agyMode = SettingsForm.popup(target: self, action: #selector(settingsAgyLaunchModeChanged(_:)))
        for mode in AgyLaunchMode.allCases {
            agyMode.addItem(withTitle: mode.displayName)
            agyMode.lastItem?.representedObject = mode.rawValue
        }
        SettingsForm.select(NiruxShellView.currentAgyLaunchMode().rawValue, in: agyMode)
        agyMode.setAccessibilityLabel("Antigravity launch mode")
        settingsAgyLaunchModePopup = agyMode

        let stuck = SettingsForm.popup(target: self, action: #selector(settingsStuckAgentMinutesChanged(_:)))
        let current = NiruxShellView.currentStuckAgentMinutes()
        // A value set outside Settings stays selectable as it is.
        for minutes in Set(PersistedSettings.stuckAgentMinuteChoices + [current]).sorted() {
            stuck.addItem(withTitle: Self.stuckAgentChoiceTitle(minutes: minutes))
            stuck.lastItem?.representedObject = minutes
        }
        SettingsForm.select(current, in: stuck)
        settingsStuckAgentPopup = stuck

        let circling = SettingsForm.checkbox(
            "Show “Stuck?” for repeated Claude failures", target: self, action: #selector(settingsCirclingHintChanged(_:))
        )
        circling.state = NiruxShellView.currentCirclingHintEnabled() ? .on : .off
        circling.toolTip = "After three nearby timeouts or five consecutive failures of one command, Claude’s row shows “Stuck?”. "
            + "Checked locally. No alerts or interruptions."
        circling.setAccessibilityHelp(circling.toolTip)
        settingsCirclingHintCheckbox = circling

        return SettingsForm.pane([
            [
                SettingsForm.header("Launch modes"),
                SettingsForm.row("Claude Code", claudeMode),
                SettingsForm.hint("Bypass and the older Skip all setting skip permission checks."),
                SettingsForm.row("Codex", codexMode),
                SettingsForm.hint(
                    "Workspace Write uses a sandbox. Full Auto allows web search and runs without a sandbox or approval prompts."
                ),
                SettingsForm.row("Antigravity", agyMode)
            ],
            [
                SettingsForm.header("Display"),
                noFlicker,
                usageLimits,
                SettingsForm.hint(Self.usageLimitsHint(for: claudeStatusLineStateReader()), under: usageLimits)
            ],
            [
                SettingsForm.header("Stuck agents"),
                SettingsForm.row("Flag unanswered requests after", stuck),
                SettingsForm.hint(
                    "One badge and alert. Silent Claude turns use the same delay with a 20-minute minimum. "
                        + "“Never” still flags silence after 20 minutes."
                ),
                circling
            ],
            missionsSection(),
            explainSection()
        ])
    }

    /// Branch Review's Explain: the model and effort its runs ask for.
    private func explainSection() -> [NSView] {
        let explain = BranchReview.ExplainSettings.saved()
        let explainModel = SettingsForm.popup(target: self, action: #selector(settingsExplainModelChanged(_:)))
        // A model set outside Settings stays selectable as it is.
        let models = BranchReview.ExplainSettings.models
        for model in models {
            explainModel.addItem(withTitle: BranchReview.ExplainSettings.displayName(of: model))
            explainModel.lastItem?.representedObject = model
        }
        // By its id: a dated id reads as an offered model's name, and a
        // popup keeps one item per title.
        if !models.contains(explain.model) {
            explainModel.addItem(withTitle: explain.model)
            explainModel.lastItem?.representedObject = explain.model
        }
        SettingsForm.select(explain.model, in: explainModel)
        explainModel.setAccessibilityLabel("Branch Review Explain model")
        settingsExplainModelPopup = explainModel

        let explainEffort = SettingsForm.popup(target: self, action: #selector(settingsExplainEffortChanged(_:)))
        for effort in BranchReview.ExplainSettings.efforts {
            explainEffort.addItem(withTitle: BranchReview.ExplainSettings.effortTitle(effort))
            explainEffort.lastItem?.representedObject = effort
        }
        SettingsForm.select(explain.effort, in: explainEffort)
        explainEffort.setAccessibilityLabel("Branch Review Explain effort")
        settingsExplainEffortPopup = explainEffort

        return [
            SettingsForm.header("Branch Review"),
            SettingsForm.row("Explain with", explainModel),
            SettingsForm.row("Effort", explainEffort),
            SettingsForm.hint(
                "Explain runs claude -p on a read-only branch copy using your signed-in account. Higher effort takes "
                    + "longer and costs more. Stops at 6 minutes or $3 at API rates."
            )
        ]
    }

    private func notificationsPane() -> NSView {
        let current = PersistedSettings.effective(Persistence.load()?.settings)
        let onlyAsks = SettingsForm.checkbox(
            "Only alert when Claude needs me", target: self, action: #selector(settingsAlertOnlyWhenClaudeAsksChanged(_:))
        )
        onlyAsks.state = current.alertOnlyWhenClaudeAsks ? .on : .off
        settingsAlertOnlyWhenClaudeAsksCheckbox = onlyAsks
        let turnStatus = SettingsForm.checkbox(
            "Show a one-line status per task", target: self, action: #selector(settingsTurnStatusChanged(_:))
        )
        turnStatus.state = current.showTurnStatus ? .on : .off
        settingsTurnStatusCheckbox = turnStatus
        let catchUp = SettingsForm.checkbox(
            "Show what happened after 15 minutes away", target: self, action: #selector(settingsCatchUpChanged(_:))
        )
        catchUp.state = current.showCatchUp ? .on : .off
        settingsCatchUpCheckbox = catchUp
        let flakyCI = SettingsForm.checkbox(
            "Flag likely flaky CI failures", target: self, action: #selector(settingsTriageCIFailuresChanged(_:))
        )
        flakyCI.state = current.triageCIFailures ? .on : .off
        settingsTriageCIFailuresCheckbox = flakyCI
        let quota = SettingsForm.checkbox(
            "Warn before and at Claude or Codex usage limits", target: self, action: #selector(settingsWarnQuotaForecastChanged(_:))
        )
        quota.state = current.warnQuotaForecast ? .on : .off
        settingsWarnQuotaForecastCheckbox = quota

        let turnData = "Each option sends every turn’s last message to Sonnet (claude -p, Claude subscription)."
        let disclosure = SettingsForm.hint(turnData)
        disclosure.setAccessibilityElement(false)
        let fallback = "If the check fails, you still get an alert. Other agents alert after every turn."
        turnStatus.setAccessibilityHelp(turnData)
        let quotaTiming = "One warning per window if Claude or Codex may hit a limit 20+ minutes before reset, "
            + "then one at the limit. Claude alerts name the top task."
        quota.setAccessibilityHelp(quotaTiming + " Nothing is sent.")
        catchUp.setAccessibilityHelp("Shows which tasks finished a turn and what merged without asking. Nothing is sent.")
        return SettingsForm.pane([
            [
                SettingsForm.header("Claude Code"),
                disclosure,
                onlyAsks,
                SettingsForm.hint(fallback, under: onlyAsks, help: turnData + " " + fallback),
                turnStatus
            ],
            [
                flakyCI,
                SettingsForm.hint(
                    "Nirux checks XCTest and Swift build logs via gh. For failing tests outside the change, Sonnet reads "
                        + "errors and test source via claude -p on the workspace’s Claude subscription. No automatic reruns.",
                    under: flakyCI
                )
            ],
            [
                SettingsForm.header("Local alerts · Nothing sent", help: quotaTiming),
                catchUp,
                quota
            ],
            [SettingsForm.hint("Banners and sounds are in System Settings › Notifications › Nirux.")]
        ])
    }

    /// Missions and sidebar permission answers, which the Lead depends on:
    /// on by default (docs/design/spaces.md, "The Lead").
    private func missionsSection() -> [NSView] {
        let handoffs = SettingsForm.checkbox("Mission handoffs", target: self, action: #selector(settingsMissionHandoffsChanged(_:)))
        handoffs.state = NiruxShellView.currentMissionHandoffsEnabled() ? .on : .off
        settingsMissionHandoffsCheckbox = handoffs
        let missionHook = SettingsForm.checkbox(
            "Deliver Mission messages via Claude hooks",
            target: self, action: #selector(settingsClaudeMissionHookChanged(_:))
        )
        missionHook.state = NiruxShellView.currentClaudeMissionHook() ? .on : .off
        missionHook.toolTip = "Claude Code 2.1.331+ receives messages even mid-turn. Drafts stay intact. Turn off to type messages at "
            + "the next empty prompt. Restart sessions to apply."
        missionHook.setAccessibilityHelp(missionHook.toolTip)
        settingsClaudeMissionHookCheckbox = missionHook
        let approvals = SettingsForm.checkbox(
            "Answer Claude permissions from the sidebar", target: self, action: #selector(settingsSidebarApprovalsChanged(_:))
        )
        approvals.state = NiruxShellView.currentSidebarApprovalsEnabled() ? .on : .off
        settingsSidebarApprovalsCheckbox = approvals

        return [
            SettingsForm.header("Missions"),
            handoffs,
            SettingsForm.hint(
                "New worktree agents exchange questions and results with their parent. Always on for Leads and their tasks.",
                under: handoffs
            ),
            missionHook,
            approvals,
            SettingsForm.hint(
                "Allow or deny once in background columns. Only short commands, reads, web fetches and searches shown in "
                    + "full. No permanent approvals.",
                under: approvals
            )
        ]
    }

    /// What turning the usage limits on does to Claude Code's status line,
    /// or why it can't work with the user's own.
    static func usageLimitsHint(for state: AgentHookInstaller.ClaudeStatusLineState) -> String {
        switch state {
        case .none, .nirux:
            return "Nirux uses Claude’s status line for limits in hosted sessions. The line stays blank and Claude hides “? "
                + "for shortcuts” in every session."
        case .foreign:
            return "Your status line in ~/.claude/settings.json stays unchanged. Claude limits are unavailable."
        case .unreadable:
            return "Can’t read ~/.claude/settings.json. Nirux leaves it unchanged. Claude limits are unavailable."
        }
    }

    static func stuckAgentChoiceTitle(minutes: Int) -> String {
        switch minutes {
        case 0: return "Never"
        case 1: return "1 minute"
        case 60: return "1 hour"
        default: return minutes % 60 == 0 ? "\(minutes / 60) hours" : "\(minutes) minutes"
        }
    }

    private func cloudPane() -> NSView {
        let pane = CloudSettingsPane(
            keychain: cloudTokens,
            readServer: NiruxShellView.currentCloudServer,
            writeServer: { [weak self] in self?.writeCloudServer($0) ?? false },
            listTasks: listCloudTasks,
            openPage: { [weak self] server in
                if let shell = self?.shell { shell.openCloudPage(server) } else { NSWorkspace.shared.open(server) }
            },
            tasksOnline: { [weak self] server in self?.shell?.cloudTaskCount(on: server) ?? 0 },
            lastCheck: { [weak self] in self?.cloudCheck },
            noteCheck: { [weak self] in self?.noteCloudCheck($0) },
            readAllSpaces: { [weak self] in self?.shell?.cloudJournalCenter.showsAllSpaces ?? false },
            writeAllSpaces: { [weak self] in self?.writeCloudAllSpaces($0) ?? false },
            readStarts: { [weak self] in
                NiruxShellView.currentCloudServer().map { $0 == self?.shell?.cloudJournalCenter.startsServer } ?? false
            },
            writeStarts: { [weak self] in self?.writeCloudStarts($0) ?? false },
            readCopies: { [weak self] in NiruxShellView.currentCloudServer().flatMap { self?.shell?.cloudJournalCenter.copies.setting(for: $0) } },
            writeCopies: { [weak self] in self?.writeCloudCopies($0) ?? false },
            includeInCopies: { [weak self] in self?.shell?.includeInCopies($0, $1) ?? false },
            countCopies: { [weak self] in self?.shell?.cloudCopies(on: $0) ?? (0, 0) },
            readLive: { [weak self] in self?.shell?.liveScreens.setting },
            writeLive: { [weak self] in self?.writeCloudLiveScreens($0) ?? false },
            devices: CloudDevicesSection(
                phones: phoneTokens, macs: cloudTokens, readServer: NiruxShellView.currentCloudServer, connect: connectCloud
            )
        )
        pane.onResize = { [weak self] in self?.settingsController?.fitToContent() }
        pane.onTokenSaved = { [weak self] in self?.shell?.forgetSetupPhone() }
        pane.devices?.onPhonesChanged = { [weak self] in self?.shell?.readSetupPhoneSoon() }
        pane.devices?.screens = shell?.screenAccess
        pane.devices?.canShareScreen = { [weak self] in self?.shell?.liveScreenEnabled == true }
        pane.devices?.screenServer = { [weak self] in self?.shell?.prepareScreenLinks($0) }
        settingsCloudPane = pane
        return pane.view
    }

    func writeCloudServer(_ server: URL?) -> Bool {
        guard Persistence.updateSettings(liveLayout: shell?.persistedState(), {
            $0.cloudServer = server?.absoluteString
            $0.liveScreenConsent = nil
            $0.leadShares = nil
        }) else { return false }
        shell?.forgetSetupPhone()
        if let center = shell?.cloudJournalCenter {
            shell?.screenAccess.select(nil)
            shell?.liveScreens.installation = nil
            shell?.liveScreenAvailabilityChanged()
            shell?.stopSharingLeads()
            center.server = (server, Date())
            shell?.keepCloudStartsClients()
            center.starts.values.forEach { $0.syncSoon() }
            center.tokenReads.values.forEach { $0.cancel() }
            center.tokenReads = [:]
            center.tokens = [:]
            center.turnedDown = [:]
            center.protocolRequests = [:]
            center.protocols = [:]
            if let server { center.retryAt[server.absoluteString] = nil }
        }
        if let settings = shell?.spaceSettings, settings.selectedTab == .defaults { settings.defaults.refreshCloudSwitch() }
        return true
    }

    func writeCloudAllSpaces(_ on: Bool) -> Bool {
        guard Persistence.updateSettings(liveLayout: shell?.persistedState(), { $0.showsAllSpacesInCloud = on }) else { return false }
        shell?.cloudJournalCenter.showsAllSpaces = on
        shell?.spaceSettings?.defaults.refreshCloudSwitch()
        return true
    }

    func writeCloudLiveScreens(_ on: Bool) -> Bool {
        guard let shell, let mac = shell.liveScreens.installation,
              mac.server == NiruxShellView.currentCloudServer() else { return false }
        let screens = shell.liveScreens
        let consent = on ? mac : nil
        if !on {
            screens.revoked = true
            shell.liveScreenAvailabilityChanged()
        }
        guard Persistence.updateSettings(liveLayout: shell.persistedState(), { $0.liveScreenConsent = consent }) else { return false }
        screens.revoked = false
        if on { shell.liveScreenAvailabilityChanged() }
        return true
    }

    func writeCloudStarts(_ on: Bool) -> Bool {
        let server = on ? NiruxShellView.currentCloudServer() : nil
        guard Persistence.updateSettings(liveLayout: shell?.persistedState(), { $0.phonesStartOn = server?.absoluteString }) else { return false }
        shell?.cloudJournalCenter.startsServer = server
        shell?.cloudJournalCenter.starts.values.forEach { $0.syncSoon() }
        return true
    }

    func writeCloudCopies(_ on: Bool) -> Bool {
        let server = on ? NiruxShellView.currentCloudServer() : nil, copies = shell?.cloudJournalCenter.copies
        let named = server.flatMap { copies?.setting(for: $0)?.covered } ?? []
        let answers = Dictionary(uniqueKeysWithValues: named.filter { $0 != .claude }.map { ($0.rawValue, true) })
        guard Persistence.updateSettings(liveLayout: shell?.persistedState(), {
            ($0.copiesLeftOn, $0.copiesAnswers) = (server?.absoluteString, answers)
        }) else { return false }
        copies?.server = server
        copies?.answers = answers
        shell?.followCloudJournalsAway(soon: true)
        return true
    }

    func noteCloudCheck(_ check: CloudCheck) {
        cloudCheck = check
        shell?.cloudJournalCenter.recheck(check.server)
        shell?.readSetupPhoneSoon()
    }

    // MARK: - Applying a change

    /// Writes one setting at once. A failed write puts the control back and
    /// says so; nothing else is written.
    @discardableResult
    private func saveSetting(revert: () -> Void, _ update: (inout PersistedSettings) -> Void) -> Bool {
        guard Persistence.updateSettings(liveLayout: shell?.persistedState(), update) else {
            revert()
            showSettingsError(Self.settingsWriteFailure)
            return false
        }
        return true
    }

    /// Built inside the action, after AppKit flipped the checkbox: puts back
    /// the state it had before the click.
    private static func toggledBack(_ checkbox: NSButton) -> () -> Void {
        let saved: NSControl.StateValue = checkbox.state == .on ? .off : .on
        return { checkbox.state = saved }
    }

    @objc func settingsKeepAwakeChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.keepMacAwakeWhileAgentsWork = enabled }) else { return }
        keepAwakeController?.setEnabled(enabled)
    }

    @objc func settingsKeepAwakeForChecksChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.keepMacAwakeWhileChecksRun = enabled }) else { return }
        keepAwakeController?.setWaitsForChecks(enabled)
    }

    /// "80%".
    static func percent(_ opacity: Double) -> String { "\(Int((opacity * 100).rounded()))%" }

    /// How long the slider stays still before its value is saved.
    static let terminalOpacitySaveDelay: TimeInterval = 0.4

    /// The terminals follow the slider at every step; the value is saved
    /// once it stays still a moment, whatever moved it (a drag, the wheel,
    /// the keyboard, VoiceOver): one write per gesture.
    @objc func settingsTerminalOpacityChanged(_ sender: NSSlider) {
        let opacity = TerminalOpacity.clamped(sender.doubleValue / 100)
        settingsTerminalOpacityLabel?.stringValue = Self.percent(opacity)
        shell?.terminalOpacity = opacity
        settingsTerminalOpacitySave?.cancel()
        let save = DispatchWorkItem { [weak self, weak sender] in
            MainActor.assumeIsolated { self?.saveTerminalOpacity(opacity, slider: sender) }
        }
        settingsTerminalOpacitySave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.terminalOpacitySaveDelay, execute: save)
    }

    private func saveTerminalOpacity(_ opacity: Double, slider: NSSlider?) {
        let saved = Persistence.load()?.settings?.terminalOpacity ?? 1
        guard opacity != saved else { return }
        let putBack = { [weak self] in
            slider?.doubleValue = saved * 100
            self?.settingsTerminalOpacityLabel?.stringValue = Self.percent(saved)
            self?.shell?.terminalOpacity = saved
        }
        _ = saveSetting(revert: putBack, { $0.terminalOpacity = opacity < 1 ? opacity : nil })
    }

    @objc func settingsAnimationsChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.animatesInterface = enabled }) else { return }
        shell?.animatesInterface = enabled
    }

    /// Where tasks without a repository get their folders, home as "~".
    private func settingsTasksFolderText() -> String {
        let folder = shell?.tasksFolder().path
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(NewTask.defaultTasksFolderName)
        return (folder as NSString).abbreviatingWithTildeInPath
    }

    /// Picks the folder tasks without a repository get theirs in. Applies to
    /// the next task: those started keep their folders. Never one in a git
    /// repository: its tasks would read as that repository's. A new place
    /// isn't trusted yet: the ⌘N sheet says so again.
    @objc func settingsChangeTasksFolder(_ sender: NSButton) {
        guard let shell else { return }
        shell.sideEffects.chooseFolder("Choose", settingsPanel) { [weak self] path in
            guard let self, let path else { return }
            // The default stays the default, made again if it goes; Start
            // refuses it, saying why, when it is in a git repository.
            let isDefault = path == shell.defaultTasksFolder
            guard isDefault || NewTask.isOutsideGit(path) else {
                return self.showSettingsError(
                    "“\((path as NSString).lastPathComponent)” is in a git repository. Pick a folder outside git for tasks without a repository."
                )
            }
            let chosen = isDefault ? nil : path
            guard self.saveSetting(revert: {}, { $0.tasksFolder = chosen; $0.startedFolderTask = false }) else { return }
            self.settingsTasksFolderLabel?.stringValue = self.settingsTasksFolderText()
        }
    }

    /// Read at each open.
    @objc func settingsOpenFilesInChanged(_ sender: NSPopUpButton) {
        let picked = (sender.selectedItem?.representedObject as? String).flatMap { $0.isEmpty ? nil : $0 }
        saveSetting(revert: { [weak self] in SettingsForm.select(self?.shell?.chosenEditor?.bundleID ?? "", in: sender) }) {
            if $0.openFilesIn != picked { $0.openFilesIn = picked }
        }
    }

    /// Read at the next launch. Only a changed choice is written: a value a
    /// newer build saved shows as the default, and picking that keeps it.
    @objc func settingsAgentResumeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let choice = AgentResumeOnLaunch(rawValue: raw)
        else { return }
        saveSetting(revert: { SettingsForm.select(NiruxShellView.currentAgentResumeOnLaunch().rawValue, in: sender) }) {
            if choice != $0.agentResumeOnLaunch ?? .defaultValue { $0.agentResumeOnLaunch = choice }
        }
    }

    @objc func settingsClaudeLaunchModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let mode = ClaudeLaunchMode(rawValue: raw) else { return }
        if saveSetting(revert: { SettingsForm.select(NiruxShellView.currentClaudeLaunchMode().rawValue, in: sender) }, {
            $0.claudeLaunchMode = mode
        }) { refreshLeadLaunchOptions() }
    }

    private func refreshLeadLaunchOptions() {
        guard let shell else { return }
        for lead in shell.workspaces where lead.isLead { lead.leadOptionsCache = nil }
        shell.updateSidebar()
    }

    @objc func settingsNoFlickerChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        saveSetting(revert: Self.toggledBack(sender)) { $0.claudeNoFlicker = enabled }
    }

    /// Installs or takes back Nirux's Claude Code status line, and shows or
    /// hides the readout's rings (see applyUsageLimits).
    @objc func settingsUsageLimitsChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.showClaudeUsageLimits = enabled }) else { return }
        applyUsageLimits(enabled: enabled)
    }

    @objc func settingsCodexLaunchModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let mode = CodexLaunchMode(rawValue: raw) else { return }
        if saveSetting(revert: { SettingsForm.select(NiruxShellView.currentCodexLaunchMode().rawValue, in: sender) }, {
            $0.codexLaunchMode = mode
        }) { refreshLeadLaunchOptions() }
    }

    @objc func settingsAgyLaunchModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let mode = AgyLaunchMode(rawValue: raw) else { return }
        saveSetting(revert: { SettingsForm.select(NiruxShellView.currentAgyLaunchMode().rawValue, in: sender) }) {
            $0.agyLaunchMode = mode
        }
    }

    @objc func settingsStuckAgentMinutesChanged(_ sender: NSPopUpButton) {
        guard let minutes = sender.selectedItem?.representedObject as? Int else { return }
        guard saveSetting(
            revert: { SettingsForm.select(NiruxShellView.currentStuckAgentMinutes(), in: sender) },
            { $0.stuckAgentMinutes = minutes }
        ) else { return }
        shell?.stuckAgentWaitThreshold = NiruxShellView.stuckWaitThreshold(minutes: minutes)
    }

    @objc func settingsCirclingHintChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.agentCirclingHint = enabled }) else { return }
        shell?.circlingHintEnabled = enabled
        shell?.updateSidebar()
    }

    /// Only a changed choice is written, and the default as none: a later
    /// default reaches whoever didn't choose, and a value a newer build
    /// saved, which shows as the default, stays.
    @objc func settingsExplainModelChanged(_ sender: NSPopUpButton) {
        let saved = BranchReview.ExplainSettings.saved()
        guard let model = sender.selectedItem?.representedObject as? String, model != saved.model else { return }
        saveSetting(revert: { SettingsForm.select(saved.model, in: sender) }) {
            $0.explainModel = model == BranchReview.ExplainSettings.defaultModel ? nil : model
        }
    }

    @objc func settingsExplainEffortChanged(_ sender: NSPopUpButton) {
        let saved = BranchReview.ExplainSettings.saved()
        guard let effort = sender.selectedItem?.representedObject as? String, effort != saved.effort else { return }
        saveSetting(revert: { SettingsForm.select(saved.effort, in: sender) }) {
            $0.explainEffort = effort == BranchReview.ExplainSettings.defaultEffort ? nil : effort
        }
    }

    @objc func settingsMissionHandoffsChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.missionHandoffsEnabled = enabled }) else { return }
        shell?.workspaces.forEach { $0.missionHandoffsEnabled = enabled }
        if enabled {
            MissionEventCenter.shared.deliverPendingEvents()
        }
    }

    @objc func settingsClaudeMissionHookChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        saveSetting(revert: Self.toggledBack(sender)) { $0.claudeMissionHook = enabled }
    }

    @objc func settingsSidebarApprovalsChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.sidebarApprovalsEnabled = enabled }) else { return }
        applySidebarApprovals(enabled: enabled)
    }

    /// Turning the option off hands every held request back to its
    /// terminal dialog.
    private func applySidebarApprovals(enabled: Bool) {
        let hooks = AgentHookCenter.shared
        let wasEnabled = hooks.approvalsEnabled
        hooks.applySidebarApprovals(enabled: enabled)
        if wasEnabled, !hooks.approvalsEnabled {
            shell?.releaseAllPermissionApprovals()
            shell?.updateSidebar()
        }
    }

    /// Choosing here answers the offer of Sonnet reading turn ends.
    @objc func settingsAlertOnlyWhenClaudeAsksChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), {
            $0.alertOnlyWhenClaudeAsks = enabled
            $0.turnReadingOfferDue = nil
        }) else { return }
        applyTurnReading(alerts: enabled, status: nil)
    }

    /// The essentials' checkbox: both options of Sonnet reading turn ends,
    /// on from off or mixed.
    @objc func settingsTurnReadingChanged(_ sender: NSButton) {
        let previous = Self.turnReadingState(PersistedSettings.effective(Persistence.load()?.settings))
        guard setTurnReading(previous != .on) else {
            sender.state = previous
            return showSettingsError(Self.settingsWriteFailure)
        }
    }

    /// Sonnet reading Claude Code's turn ends, both options at once (the
    /// essentials' checkbox, the offer): saved, shown, then applied where it
    /// changed. False when the write failed.
    @discardableResult
    func setTurnReading(_ enabled: Bool) -> Bool {
        let before = PersistedSettings.effective(Persistence.load()?.settings)
        guard Persistence.updateSettings(liveLayout: shell?.persistedState(), {
            $0.alertOnlyWhenClaudeAsks = enabled
            $0.showTurnStatus = enabled
            $0.turnReadingOfferDue = nil
        }) else { return false }
        for checkbox in [settingsTurnReadingCheckbox, settingsAlertOnlyWhenClaudeAsksCheckbox, settingsTurnStatusCheckbox] {
            checkbox?.state = enabled ? .on : .off
        }
        applyTurnReading(
            alerts: before.alertOnlyWhenClaudeAsks == enabled ? nil : enabled,
            status: before.showTurnStatus == enabled ? nil : enabled
        )
        return true
    }

    /// Settings saved outside this window (`change_setup`, its Undo): what
    /// the app applies itself, and the controls that show them.
    func settingsSaved(_ settings: PersistedSettings, replacing old: PersistedSettings) {
        let alerts = settings.alertOnlyWhenClaudeAsks == old.alertOnlyWhenClaudeAsks ? nil : settings.alertOnlyWhenClaudeAsks
        let status = settings.showTurnStatus == old.showTurnStatus ? nil : settings.showTurnStatus
        if alerts != nil || status != nil { applyTurnReading(alerts: alerts, status: status) }
        if settings.triageCIFailures, !old.triageCIFailures { Self.prepareCITriageModel() }

        for (checkbox, isOn) in [
            (settingsAnimationsCheckbox, settings.animatesInterface), (settingsNoFlickerCheckbox, settings.claudeNoFlicker != false),
            (settingsCirclingHintCheckbox, settings.agentCirclingHint), (settingsCatchUpCheckbox, settings.showCatchUp),
            (settingsWarnQuotaForecastCheckbox, settings.warnQuotaForecast), (settingsTaskNamesCheckbox, settings.generateTaskNames),
            (settingsAlertOnlyWhenClaudeAsksCheckbox, settings.alertOnlyWhenClaudeAsks), (settingsTurnStatusCheckbox, settings.showTurnStatus),
            (settingsTriageCIFailuresCheckbox, settings.triageCIFailures),
        ] { checkbox?.state = isOn ? .on : .off }
        settingsTurnReadingCheckbox?.state = Self.turnReadingState(settings)
        settingsTransparencyPicker?.show(settings.interfaceTransparency ?? .defaultValue)
        let opacity = settings.terminalOpacity ?? 1
        settingsTerminalOpacitySlider?.doubleValue = opacity * 100
        settingsTerminalOpacityLabel?.stringValue = Self.percent(opacity)
        if let popup = settingsStuckAgentPopup { SettingsForm.select(NiruxShellView.currentStuckAgentMinutes(), in: popup) }
    }

    /// The options as saved, to the hooks and the rows: `alerts`, a turn
    /// end alerts only when it asks; `status`, the line on its row. Nil
    /// leaves one as it is (back on, the rows forget their lines). Saved,
    /// they answer the offer: its card goes.
    private func applyTurnReading(alerts: Bool?, status: Bool?) {
        let hooks = AgentHookCenter.shared
        if let alerts { hooks.turnEndClassifier = Self.turnEndClassifier(enabled: alerts) }
        if let status {
            hooks.turnStatusWriter = Self.turnStatusWriter(enabled: status)
            shell?.setTurnStatus(enabled: status)
        }
        Self.publishAccountMarker(readsFinalMessages: hooks.readsFinalMessages)
        shell?.withdrawTurnReadingOffer()
    }

    /// All Settings…, under the essentials.
    @objc func settingsShowAll(_ sender: Any?) {
        settingsController?.showAll()
    }

    static func currentAlertOnlyWhenClaudeAsks() -> Bool {
        PersistedSettings.effective(Persistence.load()?.settings).alertOnlyWhenClaudeAsks
    }

    @objc func settingsGenerateTaskNamesChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        _ = saveSetting(revert: Self.toggledBack(sender), { $0.generateTaskNames = enabled })
    }

    @objc func settingsTurnStatusChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), {
            $0.showTurnStatus = enabled
            $0.turnReadingOfferDue = nil
        }) else { return }
        applyTurnReading(alerts: nil, status: enabled)
    }

    @objc func settingsCatchUpChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.showCatchUp = enabled }) else { return }
        shell?.setCatchUp(enabled: enabled)
    }

    static func currentShowTurnStatus() -> Bool {
        PersistedSettings.effective(Persistence.load()?.settings).showTurnStatus
    }

    @objc func settingsTriageCIFailuresChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        guard saveSetting(revert: Self.toggledBack(sender), { $0.triageCIFailures = enabled }) else { return }
        applyCITriage(enabled: enabled)
    }

    @objc func settingsWarnQuotaForecastChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        _ = saveSetting(revert: Self.toggledBack(sender), { $0.warnQuotaForecast = enabled })
    }

    static func currentTriageCIFailures() -> Bool {
        PersistedSettings.effective(Persistence.load()?.settings).triageCIFailures
    }

    /// The triage on or off in the shell, and the model's setup checked
    /// ahead of the first failure.
    func applyCITriage(enabled: Bool) {
        shell?.setCITriage(enabled: enabled)
        if enabled { Self.prepareCITriageModel() }
    }

    /// Checks the account the triage's model would run on (`claude
    /// --help`, `claude auth status`, in the background); tests put a
    /// double here, so that turning the option on never runs the real
    /// `claude`.
    static var prepareCITriageModel: () -> Void = { CITriageModel.runner.account.prepare() }

    /// The classifier when the option is on, its setup checked ahead of
    /// the first turn end. The caller then publishes the marker that tells
    /// hook receivers whether to keep final messages.
    static func turnEndClassifier(enabled: Bool) -> (any TurnEndClassifier)? {
        enabled && ProcessInstance.running(pid: getpid()) != nil ? makeTurnEndClassifier() : nil
    }

    /// The status line writer when its option is on, as the classifier.
    static func turnStatusWriter(enabled: Bool) -> (any TurnStatusWriter)? {
        enabled && ProcessInstance.running(pid: getpid()) != nil ? makeTurnStatusWriter() : nil
    }

    /// Has hook receivers tell which agents run on Nirux's own login
    /// (`TurnEndMarker`).
    static func publishAccountMarker(readsFinalMessages: Bool) {
        guard let me = ProcessInstance.running(pid: getpid()) else { return }
        TurnEndMarker.publish(
            app: me, environment: ProcessInfo.processInfo.environment, readsFinalMessages: readsFinalMessages
        )
    }

    /// The classifier in use; tests put a double here, so that turning the
    /// option on never runs the real `claude`.
    static var makeTurnEndClassifier: () -> any TurnEndClassifier = {
        ClaudeTurnEndClassifier.shared.prepare()
        return ClaudeTurnEndClassifier.shared
    }

    /// The status line writer in use; tests put a double here.
    static var makeTurnStatusWriter: () -> any TurnStatusWriter = {
        ClaudeTurnStatusWriter.shared.prepare()
        return ClaudeTurnStatusWriter.shared
    }

    private func showSettingsError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Settings"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if let settingsPanel {
            alert.beginSheetModal(for: settingsPanel)
        } else {
            alert.runModal()
        }
    }

    /// Drops the panes' controls; the next `showSettings` rebuilds them from
    /// persisted state.
    private func clearSettingsWindowReferences() {
        settingsCloudPane?.devices?.closeScreenCode()
        settingsCloudPane?.devices?.sheet?.close()
        settingsCloudPane = nil
        settingsTaskNamesCheckbox = nil
        settingsKeepAwakeCheckbox = nil
        settingsAnimationsCheckbox = nil
        settingsTransparencyPicker = nil
        settingsTerminalOpacitySlider = nil
        settingsTerminalOpacityLabel = nil
        settingsTasksFolderLabel = nil
        settingsAgentResumePopup = nil
        settingsOpenFilesInPopup = nil
        settingsLaunchModePopup = nil
        settingsNoFlickerCheckbox = nil
        settingsUsageLimitsCheckbox = nil
        settingsCodexLaunchModePopup = nil
        settingsAgyLaunchModePopup = nil
        settingsMissionHandoffsCheckbox = nil
        settingsClaudeMissionHookCheckbox = nil
        settingsSidebarApprovalsCheckbox = nil
        settingsStuckAgentPopup = nil
        settingsCirclingHintCheckbox = nil
        settingsExplainModelPopup = nil
        settingsExplainEffortPopup = nil
        settingsAlertOnlyWhenClaudeAsksCheckbox = nil
        settingsTurnStatusCheckbox = nil
        settingsTurnReadingCheckbox = nil
        settingsCatchUpCheckbox = nil
        settingsTriageCIFailuresCheckbox = nil
        settingsWarnQuotaForecastCheckbox = nil
    }
}

// The main window's close button quits Nirux: a running merge queue asks
// first.
extension NiruxApp: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow, let shell else { return true }
        return shell.mainWindowShouldClose()
    }

}
