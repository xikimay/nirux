import AppKit
import UserNotifications

/// Native macOS notifications for agent attention events, plus the Dock
/// badge count. In-app visuals (pulses, glows) cover the case where the
/// user is looking at Nirux; this covers the case where they aren't.
///
/// Clicking a notification routes back through `onActivate` so the shell
/// can focus the exact workspace and column that asked for attention; a CI
/// failure's buttons route through `onCIFailureAction`.
@MainActor
final class NiruxNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NiruxNotifier()
    /// Brings Nirux forward for a clicked notification (AppPresence).
    var comeForward: @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) }

    /// (workspaceID, columnIndex?) — set by the app delegate at launch.
    var onActivate: ((String, Int?) -> Void)?
    /// (workspaceID, action): a button of a CI failure notification.
    var onCIFailureAction: ((String, CIFailureAction) -> Void)?
    /// A reply typed in a turn question's notification: where it goes,
    /// its text, and the workspace and column to show when it can't go.
    var onQuickReply: ((QuickReplyTarget, String, String, Int?) -> Void)?
    /// The quota alert's Compact at turn end: its task and column; false
    /// when it no longer applies.
    var onQuotaCompact: ((String, UUID) -> Bool)?
    /// A fresh install's permission, asked at its first notification rather
    /// than at launch (`PermissionsOnDemand`): called then, once.
    var asksOnFirstNotification: (@MainActor () -> Void)?
    /// While macOS asks: the notifications posted meanwhile, shown once the
    /// permission is given.
    private var waitingForPermission: [UNNotificationRequest]?
    /// macOS's permission prompt and delivery. Tests answer and record
    /// instead: xctest never reaches UNUserNotificationCenter.
    var authorize: (_ answered: @escaping @MainActor @Sendable (Bool) -> Void) -> Void = { answered in
        // @Sendable keeps the closure nonisolated: UNUserNotificationCenter
        // invokes it on a background queue, and a MainActor-inferred closure
        // would trap the runtime isolation check there.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable granted, error in
            if let error {
                NSLog("[NiruxNotifier] authorization error: \(error.localizedDescription)")
            }
            DispatchQueue.main.async { @MainActor in answered(granted) }
        }
    }
    var deliver: (UNNotificationRequest) -> Void = { request in
        // Same background-queue callback as `authorize`'s.
        UNUserNotificationCenter.current().add(request) { @Sendable error in
            if let error {
                NSLog("[NiruxNotifier] post failed: \(error.localizedDescription)")
            }
        }
    }

    var withdraw: (String) -> Void = { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0]) }
    nonisolated private static let signedOutNotification = "claudeSignedOut"
    nonisolated private static let missionHoldPrefix = "missionHold-"
    nonisolated private static let lowBatteryNotification = "lowBattery"

    /// The turn end a notification's Reply answers: that agent's, then.
    struct QuickReplyTarget: Equatable {
        let agentUUID: String
        let turnEndedAt: TimeInterval

        var userInfo: [String: Any] { ["agentUUID": agentUUID, "turnEndedAt": turnEndedAt] }

        init(agentUUID: String, turnEndedAt: TimeInterval) {
            self.agentUUID = agentUUID
            self.turnEndedAt = turnEndedAt
        }

        init?(userInfo: [AnyHashable: Any]) {
            guard let agentUUID = userInfo["agentUUID"] as? String,
                  let turnEndedAt = userInfo["turnEndedAt"] as? TimeInterval else { return nil }
            self.init(agentUUID: agentUUID, turnEndedAt: turnEndedAt)
        }
    }

    /// The buttons of a CI failure notification (docs/design/ci-failure-actions.md).
    enum CIFailureAction: String {
        case whyFailed, rerunFailed

        var title: String {
            switch self {
            case .whyFailed: "Ask Agent Why CI Failed"
            case .rerunFailed: "Rerun Failed CI Jobs…"
            }
        }
    }

    private static let ciFailureCategory = "ciFailure"
    /// A turn that asks something: Reply…, typed into that agent. Not Yes
    /// or No: a banner comes while the user does something else, and a
    /// "yes" can start a merge or a push (those wait on the card, next to
    /// the question).
    private static let turnQuestionCategory = "turnQuestion"
    nonisolated static let quickReplyAction = "turnQuestionReply"
    /// A failure that looks flaky: the rerun comes first.
    private static let flakyCIFailureCategory = "ciFailureFlaky"
    /// A plan limit about to fill, its top spender offering a compaction.
    private static let quotaCategory = "quotaAlert"
    nonisolated static let quotaCompactAction = "quotaCompactAtTurnEnd"

    /// UNUserNotificationCenter requires a signed bundle with an identifier;
    /// `swift run` debug binaries have neither and would raise.
    var isAvailable = Bundle.main.bundleIdentifier != nil

    func setup() {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Foreground: both actions act in the app, and a rerun asks first.
        let whyFailed = UNNotificationAction(identifier: CIFailureAction.whyFailed.rawValue, title: CIFailureAction.whyFailed.title,
                                             options: [.foreground])
        let rerunFailed = UNNotificationAction(identifier: CIFailureAction.rerunFailed.rawValue, title: CIFailureAction.rerunFailed.title,
                                               options: [.foreground])
        // A locked Mac asks for an unlock before a reply goes anywhere.
        let reply = UNTextInputNotificationAction(
            identifier: Self.quickReplyAction, title: "Reply…", options: [.authenticationRequired],
            textInputButtonTitle: "Send", textInputPlaceholder: "Your answer"
        )
        let compact = UNNotificationAction(identifier: Self.quotaCompactAction, title: "Compact at turn end", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.quotaCategory, actions: [compact], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.turnQuestionCategory, actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.ciFailureCategory, actions: [whyFailed, rerunFailed], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.flakyCIFailureCategory, actions: [rerunFailed, whyFailed], intentIdentifiers: [])
        ])
    }

    /// macOS asks the user once; later calls answer at once.
    func requestAuthorization() {
        guard isAvailable else { return }
        authorize { _ in }
    }

    struct AttentionText: Equatable {
        let title: String
        let subtitle: String
        let body: String
    }

    /// "claude needs permission" / workspace / "Bash: git push origin main".
    /// Every agent-provided part is cleaned (no control characters) and
    /// bounded; without specifics the workspace title is the body.
    nonisolated static func attentionText(
        processName: String,
        workspaceTitle: String,
        reason: AgentAttentionReason?
    ) -> AttentionText {
        let name = AgentText.clean(processName, maxLength: 60) ?? "Agent"
        let headline = reason?.headline ?? "needs you"
        guard let detail = reason?.detailLine.flatMap({ AgentText.clean($0, maxLength: 200) }) else {
            return AttentionText(title: "\(name) \(headline)", subtitle: "", body: workspaceTitle)
        }
        return AttentionText(title: "\(name) \(headline)", subtitle: workspaceTitle, body: detail)
    }

    /// Post a system notification for an agent event. Suppressed while the
    /// app is active — in-app visuals already cover that case.
    func postAgentAttention(
        workspaceID: String,
        workspaceTitle: String,
        columnIndex: Int?,
        processName: String,
        reason: AgentAttentionReason?,
        quickReply: QuickReplyTarget? = nil
    ) {
        guard !NSApp.isActive else { return }
        let text = Self.attentionText(processName: processName, workspaceTitle: workspaceTitle, reason: reason)
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.subtitle = text.subtitle
        content.body = text.body
        content.sound = .default
        var info: [String: Any] = ["workspaceID": workspaceID]
        if let columnIndex { info["columnIndex"] = columnIndex }
        if let quickReply {
            content.categoryIdentifier = Self.turnQuestionCategory
            info.merge(quickReply.userInfo) { current, _ in current }
        }
        content.userInfo = info
        post(content)
    }

    /// A Mission child's question that came to the user, or its completion.
    /// The child's card is the durable surface; this banner covers the user
    /// being in another app.
    func postMissionEvent(
        workspaceID: String,
        workspaceTitle: String,
        columnIndex: Int?,
        kind: MissionEvent.Kind,
        message: String
    ) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        switch kind {
        case .question: content.title = "Mission needs input"
        case .completed: content.title = "Mission completed"
        case .response, .instruction, .acknowledged, .didNotStart: return
        }
        content.subtitle = workspaceTitle
        content.body = message
        content.sound = .default
        var info: [String: Any] = ["workspaceID": workspaceID]
        if let columnIndex { info["columnIndex"] = columnIndex }
        content.userInfo = info
        post(content)
    }

    /// "CI failed" / workspace / "#52: test, lint". Check names come from
    /// GitHub: cleaned and bounded like an agent's text.
    func postCIFailure(
        workspaceID: String, workspaceTitle: String, pullRequest: Int, checkNames: [String], flakyReason: String? = nil
    ) {
        guard !NSApp.isActive else { return }
        let text = Self.ciFailureText(pullRequest: pullRequest, checkNames: checkNames, flakyReason: flakyReason)
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.subtitle = workspaceTitle
        content.body = text.body
        content.sound = .default
        content.categoryIdentifier = flakyReason == nil ? Self.ciFailureCategory : Self.flakyCIFailureCategory
        content.userInfo = ["workspaceID": workspaceID]
        post(content)
    }

    /// "CI failed" and "#52: test, lint"; for a failure that looks flaky
    /// (docs/design/ci-failure-triage.md), "CI failed · likely flaky" and the
    /// reason on a line of its own. The reason is cleaned again here: it
    /// may be a model's sentence about a log.
    nonisolated static func ciFailureText(pullRequest: Int, checkNames: [String], flakyReason: String?) -> (title: String, body: String) {
        let checks = AgentText.clean("#\(pullRequest): " + checkNames.joined(separator: ", "), maxLength: 200) ?? ""
        guard let reason = flakyReason.flatMap({ AgentText.clean($0, maxLength: CITriage.reasonLength) }) else {
            return ("CI failed", checks)
        }
        return ("CI failed · likely flaky", checks + "\n" + reason)
    }

    /// "Setup script failed" / workspace: a new worktree's setup script
    /// failed (SpaceSetupScript). Clicking focuses its terminal.
    func postSetupFailure(workspaceID: String, workspaceTitle: String) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "Setup script failed"
        content.subtitle = workspaceTitle
        content.body = "Agent started. Check its terminal for errors."
        content.sound = .default
        content.userInfo = ["workspaceID": workspaceID, "columnIndex": 0]
        post(content)
    }

    /// A session an iPhone started went wrong. Clicking focuses it, if it opened.
    func postPhoneStart(workspaceID: String?, reason: String) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "Session started from iPhone"
        content.body = reason
        content.sound = .default
        content.userInfo = workspaceID.map { ["workspaceID": $0, "columnIndex": 0] } ?? [:]
        post(content)
    }

    /// A plan limit about to fill, or full (`QuotaAlerter`): a click opens
    /// the task that spends it most; its button queues that task's
    /// compaction. Not while the app is active (the title bar says it): it
    /// comes once Nirux is in the background, if still due.
    func postQuotaAlert(_ notice: () -> QuotaAlerter.Notice) -> Bool {
        guard !NSApp.isActive, isAvailable else { return false }
        let notice = notice()
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        var info: [String: Any] = [:]
        if let workspaceID = notice.workspaceID { info["workspaceID"] = workspaceID }
        if let column = notice.compactColumn {
            info["compactColumn"] = column.uuidString
            content.categoryIdentifier = Self.quotaCategory
        }
        content.userInfo = info
        post(content)
        return true
    }

    /// The quota alert's button pressed once its task no longer offers
    /// Compact at turn end: said where the user is. A click opens the task.
    func postQuotaCompactRefused(workspaceID: String) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "Compaction unavailable"
        content.body = "Claude’s turn ended or its context shrank. Check the task row."
        content.userInfo = ["workspaceID": workspaceID]
        post(content)
    }

    /// Claude signed out: one notification, its count kept up to date
    /// without another sound. False when nothing was posted.
    func postSignedOut(workspaceID: String, columnIndex: Int?, title: String, body: String, isUpdate: Bool) -> Bool {
        guard !NSApp.isActive, isAvailable else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if !isUpdate { content.sound = .default }
        var info: [String: Any] = ["workspaceID": workspaceID]
        if let columnIndex { info["columnIndex"] = columnIndex }
        content.userInfo = info
        post(content, as: Self.signedOutNotification)
        return true
    }

    func withdrawSignedOut() {
        guard isAvailable else { return }
        waitingForPermission?.removeAll { $0.identifier == Self.signedOutNotification }
        withdraw(Self.signedOutNotification)
    }

    func postMissionHold(workspaceID: String, title: String, column: Int, body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Message waiting for " + title
        content.body = body
        content.sound = .default
        content.userInfo = ["workspaceID": workspaceID, "columnIndex": column]
        post(content, as: Self.missionHoldPrefix + workspaceID + "-\(column)")
    }

    /// Comes over Nirux too: the user may be away from it.
    func postLowBattery(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        post(content, as: Self.lowBatteryNotification)
    }

    /// Post a "download finished" notification; clicking reveals the file
    /// in Finder. Suppressed while the app is active.
    func postDownloadFinished(filename: String, fileURL: URL) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "Download finished"
        content.body = filename
        content.userInfo = ["filePath": fileURL.path]
        post(content)
    }

    /// One of the same `identifier` takes the place of the last.
    private func post(_ content: UNMutableNotificationContent, as identifier: String = UUID().uuidString) {
        guard isAvailable else { return }
        if let replaced = waitingForPermission?.first(where: { $0.identifier == identifier }) {
            content.sound = content.sound ?? replaced.content.sound
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        if waitingForPermission != nil {
            waitingForPermission?.removeAll { $0.identifier == identifier }
            waitingForPermission?.append(request)
            return
        }
        guard let asks = asksOnFirstNotification else { return deliver(request) }
        asksOnFirstNotification = nil
        waitingForPermission = [request]
        asks()
        authorize { [weak self] granted in
            guard let self, let waiting = waitingForPermission else { return }
            waitingForPermission = nil
            if granted { waiting.forEach(deliver) }
        }
    }

    /// Dock tile badge: number of workspaces waiting for attention.
    func updateDockBadge(attentionCount: Int) {
        NSApp.dockTile.badgeLabel = attentionCount > 0 ? String(attentionCount) : nil
    }

    /// Drop delivered notifications once the user is back — stale banners
    /// for already-seen workspaces are noise.
    func clearDelivered() {
        waitingForPermission = waitingForPermission.map { _ in [] }
        guard isAvailable else { return }
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let click = Click(
            userInfo: response.notification.request.content.userInfo, actionIdentifier: response.actionIdentifier,
            userText: (response as? UNTextInputNotificationResponse)?.userText
        )
        // Answer synchronously — sending the closure into the MainActor task
        // below would risk a data race.
        completionHandler()
        Task { @MainActor in self.open(click) }
    }

    /// A clicked notification, read from what UserNotifications hands over.
    struct Click: Sendable {
        let workspaceID: String?
        let columnIndex: Int?
        let filePath: String?
        let ciFailureAction: CIFailureAction?
        let quickReply: String?
        let quickReplyTarget: QuickReplyTarget?
        /// The column whose compaction the quota alert's button queues.
        let quotaCompactColumn: UUID?

        init(userInfo: [AnyHashable: Any], actionIdentifier: String, userText: String?) {
            workspaceID = userInfo["workspaceID"] as? String
            columnIndex = userInfo["columnIndex"] as? Int
            filePath = userInfo["filePath"] as? String
            ciFailureAction = CIFailureAction(rawValue: actionIdentifier)
            quickReply = actionIdentifier == NiruxNotifier.quickReplyAction ? userText : nil
            quickReplyTarget = QuickReplyTarget(userInfo: userInfo)
            quotaCompactColumn = actionIdentifier == NiruxNotifier.quotaCompactAction
                ? (userInfo["compactColumn"] as? String).flatMap(UUID.init(uuidString:)) : nil
        }
    }

    func open(_ click: Click) {
        // Download notifications reveal the file instead of focusing a
        // workspace.
        if let filePath = click.filePath {
            NSWorkspace.shared.selectFile(filePath, inFileViewerRootedAtPath: "")
            return
        }
        // A reply goes in without bringing Nirux forward (the handler
        // does when it can't).
        if let quickReply = click.quickReply, let target = click.quickReplyTarget, let workspaceID = click.workspaceID {
            onQuickReply?(target, quickReply, workspaceID, click.columnIndex)
            return
        }
        // Queued without bringing Nirux forward; refused, a banner says so there.
        if let workspaceID = click.workspaceID, let column = click.quotaCompactColumn {
            if onQuotaCompact?(workspaceID, column) == false { postQuotaCompactRefused(workspaceID: workspaceID) }
            return
        }
        comeForward()
        if let workspaceID = click.workspaceID, let action = click.ciFailureAction {
            onCIFailureAction?(workspaceID, action)
        } else if let workspaceID = click.workspaceID {
            onActivate?(workspaceID, click.columnIndex)
        }
    }

    /// No banners while frontmost — the in-app pulses cover it — but for a low battery.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(Self.presentation(overNirux: notification.request.identifier))
    }

    nonisolated static func presentation(overNirux identifier: String) -> UNNotificationPresentationOptions {
        identifier == lowBatteryNotification || identifier.hasPrefix(missionHoldPrefix) ? [.banner, .list, .sound] : []
    }
}
