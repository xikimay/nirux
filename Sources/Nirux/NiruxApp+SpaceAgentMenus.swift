import AppKit

// MARK: - Space, Workspaces, Agent and Help menus

/// The palette's commands have a menu bar item, so the Help menu's search
/// finds them with their shortcut (docs/design/spaces.md, Interface), but
/// for the few left to the palette alone (the isolated browser, cookies,
/// checkpoints).
extension NiruxApp {
    // MARK: Space

    /// Whatever the sidebar's "New Space…" does.
    @objc func newSpace(_ sender: Any?) {
        shell?.sidebar.onCreateProfile?()
    }

    /// ⌥⌘1…⌥⌘9: the space at that place in the picker.
    @objc func selectSpaceByNumber(_ sender: NSMenuItem) {
        shell?.selectSpace(number: sender.tag)
    }

    @objc func showActiveSpaceSettings(_ sender: Any?) {
        guard let shell else { return }
        shell.showSpaceSettings(profileID: shell.activeProfileID)
    }

    @objc func toggleProduct(_ sender: Any?) {
        guard let shell, shell.window?.attachedSheet == nil else { return }
        if shell.productRegister == nil { shell.showProductRegister() } else { shell.dismissProduct() }
    }

    @objc func toggleKnowledge(_ sender: Any?) {
        guard let shell, shell.window?.attachedSheet == nil else { return }
        if shell.knowledgeView == nil { shell.showKnowledge() } else { shell.dismissKnowledge() }
    }

    @objc func openBoard(_ sender: Any?) {
        shell?.openProjectBoard()
    }

    /// ⌃⌘L: the active space's Lead, started when it has none; General
    /// has none.
    @objc func focusLead(_ sender: Any?) {
        shell?.focusOrStartLead()
    }

    /// Board, Lead, Restart Lead and Session History… show once they have something; their shortcuts work all the
    /// same. Without a window, the menu looks as it always did.
    @MainActor
    func showsSpaceItem(_ item: NSMenuItem) -> Bool {
        guard let shell, let action = item.action else { return true }
        let space = shell.activeProfileID
        switch action {
        case #selector(openBoard(_:)): return shell.showsBoard(inSpace: space)
        case #selector(showSessionHistory(_:)): return shell.hasSessionHistory(inSpace: space)
        case #selector(focusLead(_:)), #selector(restartLead(_:)): return shell.leadWorkspace(inSpace: space) != nil
        default: return true
        }
    }

    static let teamActions = [#selector(openBoard(_:)), #selector(focusLead(_:)), #selector(restartLead(_:))]

    /// Without a window, the menus look as they always did.
    @MainActor
    var activeSpaceHasTeam: Bool {
        shell.map { $0.hasTeam(inSpace: $0.activeProfileID) } ?? true
    }

    static let leadItemTitle = "Lead"

    /// Enabled while the active space has a Lead.
    @objc func restartLead(_ sender: Any?) {
        guard let shell else { return }
        shell.requestRestartLead(spaceID: shell.activeProfileID)
    }

    @objc func showSessionHistory(_ sender: Any?) {
        shell?.showSessionHistory()
    }

    @objc func cleanUpMergedWorktrees(_ sender: Any?) {
        shell?.showWorktreeCleanupPanel()
    }

    // MARK: Workspaces

    @objc func closeFinishedTasks(_ sender: Any?) {
        shell?.closeFinishedTasks()
    }

    @objc func openWorktree(_ sender: Any?) {
        shell?.showWorktreeListPalette()
    }

    @objc func newSquad(_ sender: Any?) {
        shell?.showNewSquadSheet()
    }

    /// The card menu's New Sub-task…, for the workspace in front.
    @objc func newSubtask(_ sender: Any?) {
        guard let shell, shell.activeWorkspaceOffersSubtask else { return }
        shell.handleWorkspaceSidebarAction(.newSubtask, workspaceIndex: shell.activeWSIndex)
    }

    @objc func editWorkspaceContext(_ sender: Any?) {
        guard let shell else { return }
        shell.showWorkspaceContextPanel(workspaceIndex: shell.activeWSIndex)
    }

    // MARK: Agent

    @objc func newAgent(_ sender: Any?) {
        guard let agent = (sender as? NSMenuItem)?.representedObject as? CodingAgent else { return }
        shell?.openAgent(agent)
    }

    @objc func reviewBranch(_ sender: Any?) {
        shell?.openBranchReview(in: shell?.activeWorkspace)
    }

    @objc func installAgentSkills(_ sender: Any?) {
        shell?.installAgentSkills()
    }

    @objc func installNiruxCommand(_ sender: Any?) {
        shell?.installNiruxCommand()
    }

    // MARK: Columns and Help

    @objc func openEditor(_ sender: Any?) {
        shell?.openEditorColumn()
    }

    @objc func showGettingStarted(_ sender: Any?) {
        shell?.showOnboardingChecklist()
    }

    // MARK: - Menus

    /// Space Settings acts on the space in front (docs/design/spaces.md, S8).
    @MainActor
    func spaceMenuItem() -> NSMenuItem {
        let menu = SpaceListMenu(
            title: "Space",
            profiles: { [weak self] in self?.shell?.sidebar.lastProfiles ?? [] },
            shows: { [weak self] item in self?.showsSpaceItem(item) ?? true }
        )
        menu.addItem(withTitle: SidebarView.newSpaceTitle, action: #selector(newSpace(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SidebarView.spaceSettingsTitle, action: #selector(showActiveSpaceSettings(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Product", action: #selector(toggleProduct(_:)), shortcut: .product)
        menu.addItem(withTitle: SidebarView.knowledgeTitle, action: #selector(toggleKnowledge(_:)), shortcut: .knowledge)
        menu.optionalItems = [
            menu.addItem(withTitle: "Board", action: #selector(openBoard(_:)), shortcut: .board),
            menu.addItem(withTitle: Self.leadItemTitle, action: #selector(focusLead(_:)), shortcut: .lead),
            menu.addItem(withTitle: NiruxShellView.restartLeadTitle, action: #selector(restartLead(_:)), keyEquivalent: ""),
            menu.addItem(withTitle: "Session History…", action: #selector(showSessionHistory(_:)), keyEquivalent: "")
        ]
        menu.addItem(.separator())

        let previousSpaceItem = menu.addItem(withTitle: "Previous Space", action: #selector(previousSpace(_:)), keyEquivalent: "\u{F702}")
        previousSpaceItem.keyEquivalentModifierMask = [.command, .option]
        let nextSpaceItem = menu.addItem(withTitle: "Next Space", action: #selector(nextSpace(_:)), keyEquivalent: "\u{F703}")
        nextSpaceItem.keyEquivalentModifierMask = [.command, .option]
        let overviewItem = menu.addItem(withTitle: "Space Overview", action: #selector(showSpaceOverview(_:)), keyEquivalent: "\u{F700}")
        overviewItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(.separator())
        menu.addSpaceItems()
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clean Up Merged Worktrees…", action: #selector(cleanUpMergedWorktrees(_:)), keyEquivalent: "")
        let item = NSMenuItem()
        item.submenu = menu
        return item
    }

    @MainActor
    func workspacesMenuItem() -> NSMenuItem {
        let menu = NSMenu(title: "Workspaces")
        menu.addItem(withTitle: "New…", action: #selector(newWorkspace(_:)), shortcut: .newWorkspace)
        menu.addItem(withTitle: NiruxShellView.newSquadTitle, action: #selector(newSquad(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SidebarView.newSubtaskTitle, action: #selector(newSubtask(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Open Worktree…", action: #selector(openWorktree(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: NiruxShellView.renameTitle(isAgent: false), action: #selector(renameWorkspace(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SidebarView.contextTitle, action: #selector(editWorkspaceContext(_:)), keyEquivalent: "")
        menu.addItem(withTitle: NiruxShellView.closeFinishedTasksTitle, action: #selector(closeFinishedTasks(_:)), keyEquivalent: "")
        menu.addItem(.separator())

        let workspaceUpItem = menu.addItem(withTitle: "Previous Workspace", action: #selector(workspaceUp(_:)), keyEquivalent: "\u{F700}")
        workspaceUpItem.keyEquivalentModifierMask = .command
        menu.addItem(Self.controlAlternate(of: workspaceUpItem))
        let workspaceDownItem = menu.addItem(withTitle: "Next Workspace", action: #selector(workspaceDown(_:)), keyEquivalent: "\u{F701}")
        workspaceDownItem.keyEquivalentModifierMask = .command
        menu.addItem(Self.controlAlternate(of: workspaceDownItem))
        let item = NSMenuItem()
        item.submenu = menu
        return item
    }

    @MainActor
    func agentMenuItem() -> NSMenuItem {
        let menu = NSMenu(title: "Agent")
        for agent in CodingAgent.launchable {
            menu.addItem(withTitle: "New \(agent.productName)", action: #selector(newAgent(_:)), keyEquivalent: "")
                .representedObject = agent
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Next Waiting Task", action: #selector(jumpToNextWaitingAgent(_:)), shortcut: .nextWaitingAgent)
        menu.addItem(withTitle: "Resume All Sessions", action: #selector(resumeAllAgents(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Review Branch", action: #selector(reviewBranch(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Install Skills", action: #selector(installAgentSkills(_:)), keyEquivalent: "")
        menu.addItem(withTitle: NiruxShellView.installNiruxCommandTitle, action: #selector(installNiruxCommand(_:)), keyEquivalent: "")
        let item = NSMenuItem()
        item.submenu = menu
        return item
    }

    static let helpMenuTag = 2

    /// setupMenus hands this menu to NSApp.helpMenu, and macOS adds its
    /// search field on top.
    @MainActor
    func helpMenuItem() -> NSMenuItem {
        let menu = NSMenu(title: "Help")
        menu.addItem(withTitle: "Getting Started", action: #selector(showGettingStarted(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "What’s New", action: #selector(showWhatsNew(_:)), keyEquivalent: "")
        let item = NSMenuItem()
        item.tag = Self.helpMenuTag
        item.submenu = menu
        return item
    }
}

/// The menu bar's Space menu. Its spaces (⌥⌘1…⌥⌘9) are nine fixed items
/// that follow the picker's list whenever it changes (AppKit doesn't update
/// a menu before matching its key equivalents) and when the menu opens;
/// those past the last space hide. The optional items show as `shows`
/// says when the menu opens, their shortcuts still validated.
@MainActor
final class SpaceListMenu: NSMenu, NSMenuDelegate {
    private let profiles: @MainActor () -> [ProfileInfo]
    private let shows: @MainActor (NSMenuItem) -> Bool
    private(set) var spaceItems: [NSMenuItem] = []
    var optionalItems: [NSMenuItem] = [] {
        didSet { for item in optionalItems { item.allowsKeyEquivalentWhenHidden = true } }
    }
    private var describedProfiles: [ProfileInfo]?

    init(title: String, profiles: @escaping @MainActor () -> [ProfileInfo], shows: @escaping @MainActor (NSMenuItem) -> Bool) {
        self.profiles = profiles
        self.shows = shows
        super.init(title: title)
        delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(spacesDidChange(_:)), name: SidebarView.spacesDidChangeNotification, object: nil
        )
    }

    @objc private func spacesDidChange(_ notification: Notification) {
        refresh()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    func addSpaceItems() {
        for number in 1...9 {
            let item = addItem(
                withTitle: "Space \(number)", action: #selector(NiruxApp.selectSpaceByNumber(_:)), keyEquivalent: ""
            )
            item.tag = number
            item.isHidden = true
            spaceItems.append(item)
        }
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in optionalItems { item.isHidden = !shows(item) }
        refresh()
        // A separator shows only after a shown item.
        var afterShownItem = false
        for item in items {
            if item.isSeparatorItem {
                item.isHidden = !afterShownItem
                afterShownItem = false
            } else if !item.isHidden {
                afterShownItem = true
            }
        }
    }

    func refresh() {
        // Draw the dots again only on a change.
        let profiles = profiles()
        guard profiles != describedProfiles else { return }
        describedProfiles = profiles
        for (position, item) in spaceItems.enumerated() {
            guard let profile = profiles[safe: position] else {
                item.isHidden = true
                item.keyEquivalent = ""
                continue
            }
            SidebarView.describeSpace(item, profile: profile, position: position)
            // The picker's count and tooltip, not the menu bar's business.
            item.badge = nil
            item.toolTip = nil
            item.isHidden = false
        }
    }
}
