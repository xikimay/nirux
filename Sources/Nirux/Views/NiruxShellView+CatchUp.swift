import AppKit
import NiruxCore

/// The catch-up's state on the shell (see `SidebarCatchUp`).
struct CatchUpState {
    var tracker: AwayTracker
    /// The tasks whose last turn ended while the user was away, latest
    /// first; each goes once opened or answered.
    var workspaceIDs: [String] = []
    /// When the absence that listed each began (epoch seconds).
    var awaySince: [String: TimeInterval] = [:]
    /// What merged without asking while the user was away, by space, as the card has it (`readRecaps`).
    var merged: [String: [Agreement.Intent]] = [:]
    /// The spaces whose line the user put away from another one, until they are back again: each has its own card.
    var quietSpaces: Set<String> = []
    /// The card came with the user, who is still there: it follows the log.
    var followsLog = false
    /// The user hasn't been in front since the launch: Nirux doesn't know for how long they were away.
    var isFirstReturn = false
    /// The one under way, which shows unless the user or another came first.
    var logRead: UUID?
    /// The spaces GitHub was read for since the user is back.
    var spacesAskedAbout: Set<String> = []
    var isExpanded = false
    /// The user's macOS session is switched out (another account in
    /// front), as its notifications said.
    var isSessionSwitchedOut = false
    /// The tracker follows the system (`wireCatchUp`). A shell that
    /// doesn't (tests) only moves with what it is told.
    var followsSystem = false
}

extension NiruxShellView {
    /// The shortest absence that brings the card back with the user.
    static let catchUpAbsence: TimeInterval = 15 * 60

    /// Away and back: Nirux in front or not, the user's macOS session
    /// switched out or in (another account is used as often as a locked
    /// screen), the screen asleep or locked. Each notification reads the
    /// state again (`awayConditionsNow`); one that says the user left
    /// counts as well, in case the state read lags it. The app's shell
    /// only (`NiruxApp`): other processes' windows take the activation.
    func wireCatchUp() {
        catchUpState.followsSystem = true
        startAway(missing: awayConditionsNow())
        let app = NotificationCenter.default
        let system = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        // `switchedOut`: what a session notification says of the session.
        let changes: [(NotificationCenter, Notification.Name, leaving: AwayTracker.Condition?, switchedOut: Bool?)] = [
            (app, NSApplication.didBecomeActiveNotification, nil, nil),
            (app, NSApplication.didResignActiveNotification, .appActive, nil),
            (system, NSWorkspace.sessionDidBecomeActiveNotification, nil, false),
            (system, NSWorkspace.sessionDidResignActiveNotification, .sessionActive, true),
            (system, NSWorkspace.screensDidWakeNotification, nil, nil),
            (system, NSWorkspace.screensDidSleepNotification, .screenAwake, nil),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), nil, nil),
            (distributed, Notification.Name("com.apple.screenIsLocked"), .screenUnlocked, nil)
        ]
        for (center, name, leaving, switchedOut) in changes {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let switchedOut { self.catchUpState.isSessionSwitchedOut = switchedOut }
                    self.noteAway(missing: self.awayConditionsNow().union(leaving.map { [$0] } ?? []))
                }
            }
            catchUpObservers.add(token, on: center)
        }
    }

    /// At launch, in front or not.
    func startAway(missing: Set<AwayTracker.Condition>, now: TimeInterval = Date().timeIntervalSince1970) {
        catchUpState.tracker = AwayTracker(missing: missing, now: now)
        catchUpState.isFirstReturn = !missing.isEmpty
        if missing.isEmpty { followLog() }
    }

    /// What keeps the user away now: Nirux not in front, the session
    /// switched out (as its notifications said: a remote login is never
    /// on the console), the screen locked or the main display asleep, read
    /// from the system rather than from the notifications' order (a locked
    /// screen's reach an inactive app late, merged).
    func awayConditionsNow() -> Set<AwayTracker.Condition> {
        var missing: Set<AwayTracker.Condition> = []
        if !NSApp.isActive { missing.insert(.appActive) }
        if catchUpState.isSessionSwitchedOut { missing.insert(.sessionActive) }
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           session["CGSSessionScreenIsLocked"] as? Bool == true {
            missing.insert(.screenUnlocked)
        }
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { missing.insert(.screenAwake) }
        return missing
    }

    /// Back after `catchUpAbsence` or more, the tasks whose last turn
    /// ended meanwhile go on the card, ahead of what it still holds. Shown
    /// after the activation's own work (see `clearAllAgentAttention`),
    /// from the rows on screen; the next refresh brings the rest. What
    /// merged without asking comes with it, and alone at the first return
    /// after a launch.
    func noteAway(missing: Set<AwayTracker.Condition>, now: TimeInterval = Date().timeIntervalSince1970) {
        let suspended = !missing.isDisjoint(with: [.sessionActive, .screenAwake, .screenUnlocked])
        if suspended != liveScreens.suspended {
            liveScreens.suspended = suspended
            liveScreenAvailabilityChanged()
        }
        let change = catchUpState.tracker.update(missing: missing, at: now)
        if change == .wentAway { catchUpState.followsLog = false }
        guard case .cameBack(let since)? = change else { return }
        let isLong = now - since >= Self.catchUpAbsence, isFirst = catchUpState.isFirstReturn
        catchUpState.isFirstReturn = false
        if isLong || isFirst { followLog() }
        guard catchUpEnabled, isLong else { return }
        let ended = tasksWhoseTurnEnded(after: since, until: now)
        guard !ended.isEmpty else { return }
        catchUpState.isExpanded = false
        for id in ended where catchUpState.awaySince[id] == nil { catchUpState.awaySince[id] = since }
        catchUpState.workspaceIDs = ended + catchUpState.workspaceIDs.filter { !ended.contains($0) }
        DispatchQueue.main.async { [weak self] in self?.showCatchUpCard() }
    }

    /// The card now, brought into view and said to VoiceOver.
    func showCatchUpCard() {
        sidebar.catchUp = sidebarCatchUp(infos: sidebar.displayedWorkspaceInfos)
        sidebar.refreshCatchUpCard(reveal: true)
        guard let card = sidebar.catchUp, sidebar.isExpanded else { return }
        NSAccessibility.post(
            element: sidebar, notification: .announcementRequested,
            userInfo: [.announcement: card.accessibilityLabel, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }

    /// The tasks whose last turn ended in (`since`, `now`], latest first:
    /// not the Lead (its row has no line), nor one closing. The one on
    /// screen, which the user sees as they come back, and an archived one
    /// go from the list as the card is built (`sidebarCatchUp`).
    func tasksWhoseTurnEnded(after since: TimeInterval, until now: TimeInterval) -> [String] {
        workspaces.compactMap { workspace -> (id: String, endedAt: TimeInterval)? in
            guard !workspace.isLead, !workspace.isClosing else { return nil }
            let endedAt = workspace.columns.compactMap { $0.pty?.agentLastTurnEndedAt }.filter { $0 > since && $0 <= now }.max()
            return endedAt.map { (workspace.id, $0) }
        }
        .sorted { $0.endedAt > $1.endedAt }
        .map(\.id)
    }

    /// The card, from the rows the sidebar shows: the listed tasks of this
    /// space, then a line for each other space that has some. A task the
    /// user opened since (on screen while they are in front), or closed,
    /// is no longer listed.
    func sidebarCatchUp(infos: [WorkspaceInfo]) -> SidebarCatchUp? {
        checkAway()
        guard catchUpEnabled, !(catchUpState.workspaceIDs.isEmpty && catchUpState.merged.isEmpty) else { return nil }
        if catchUpState.tracker.awaySince == nil, let onScreen = workspaces[safe: activeWSIndex]?.id {
            catchUpState.workspaceIDs.removeAll { $0 == onScreen }
        }
        // Closed or archived since.
        catchUpState.workspaceIDs.removeAll { id in !workspaces.contains { $0.id == id && !$0.isClosing && !$0.isInactive } }
        catchUpState.awaySince = catchUpState.awaySince.filter { catchUpState.workspaceIDs.contains($0.key) }
        let order = Dictionary(catchUpState.workspaceIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = infos.filter { order[$0.id] != nil }.map(SidebarCatchUp.row(for:)).sorted {
            ($0.kind, order[$0.workspaceID] ?? 0) < ($1.kind, order[$1.workspaceID] ?? 0)
        }
        let shown = Set(rows.map(\.workspaceID))
        var elsewhere: [String: Int] = [:]
        for id in catchUpState.workspaceIDs where !shown.contains(id) {
            if let profileID = workspaces.first(where: { $0.id == id })?.profileID { elsewhere[profileID, default: 0] += 1 }
        }
        let merges = catchUpState.merged.filter { $0.key == activeProfileID || !catchUpState.quietSpaces.contains($0.key) }
        let otherSpaces = profiles.compactMap { profile -> SidebarCatchUp.OtherSpace? in
            let count = elsewhere[profile.id] ?? 0, merged = profile.id == activeProfileID ? 0 : merges[profile.id]?.count ?? 0
            return count + merged == 0 ? nil : .init(profileID: profile.id, name: profile.name, count: count, merged: merged)
        }
        let recap = sidebarRecap(inSpace: activeProfileID)
        guard !rows.isEmpty || !otherSpaces.isEmpty || recap != nil else { return nil }
        let since = catchUpState.awaySince.values + merges.values.joined().compactMap(\.awaySince)
        return SidebarCatchUp(
            since: SidebarCatchUp.sinceText(since.min() ?? 0), rows: rows, otherSpaces: otherSpaces, isExpanded: catchUpState.isExpanded,
            recap: recap
        )
    }

    /// A notification that never came back would keep the user away.
    func checkAway() {
        guard catchUpState.followsSystem, catchUpState.tracker.awaySince != nil, NSApp.isActive else { return }
        noteAway(missing: awayConditionsNow())
    }

    func handleCatchUpAction(_ action: SidebarCatchUpAction) {
        switch action {
        case .dismiss:
            catchUpState.workspaceIDs = []
            catchUpState.awaySince = [:]
            tell(catchUpState.merged[activeProfileID] ?? [], inSpace: activeProfileID)
            catchUpState.quietSpaces = Set(catchUpState.merged.keys)
        case .agreements:
            showAgreements(telling: catchUpState.merged[activeProfileID] ?? [])
        case .toggle:
            catchUpState.isExpanded.toggle()
        case .open(let workspaceID):
            // As its row would: the column that asks or broke. It goes
            // from the card once on screen.
            let column = sidebar.displayedWorkspaceInfos.first { $0.id == workspaceID }?.clickedColumn
            focusWorkspace(id: workspaceID, column: column)
        case .space(let profileID):
            selectProfile(profileID)
        }
        updateSidebar()
    }

    /// The user answered a listed task from its row (Yes, No, Reply…
    /// sent, Allow, Deny, Resume): it was seen.
    func noteCatchUpTaskAnswered(workspaceIndex: Int) {
        guard let id = workspaces[safe: workspaceIndex]?.id else { return }
        catchUpState.workspaceIDs.removeAll { $0 == id }
    }

    /// The option on or off at once; off, the card goes.
    func setCatchUp(enabled: Bool) {
        catchUpEnabled = enabled
        if !enabled {
            catchUpState.workspaceIDs = []
            catchUpState.awaySince = [:]
            forgetRecaps()
        }
        updateSidebar()
    }
}
