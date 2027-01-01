import AppKit

/// What a click on an agent's request answers, wherever the request shows:
/// a row's block in the sidebar, the glass interface's inbox and the rail's
/// callout (docs/design/glass-interface.md). `RequestChoices` gives each
/// request its buttons, their words and their order, and the words that
/// stand in for them, so the three never disagree; every answer reaches the
/// receiver the rows use.
enum RequestChoice: Hashable {
    case permission(PermissionApproval.Behavior)
    case turn(SidebarTurnAnswer)
    /// A task agent's question (Missions): Reply… opens the reply panel.
    case mission(SidebarMissionAnswer)
    /// Nirux's own card.
    case ask(AskAnswer)

    /// Names the answer in arming keys.
    var key: String {
        switch self {
        case .permission(let behavior): return "permission.\(behavior.rawValue)"
        case .turn(let answer): return "turn.\(answer.rawValue)"
        case .mission(let answer): return "mission.\(answer.rawValue)"
        case .ask(let answer): return "ask.\(answer)"
        }
    }
}

enum AskAnswer: Hashable {
    case yes, no, review
    case tick(line: String)
    /// Where the user does a line themselves.
    case open(line: String)
}

/// One answer's button.
struct RequestButton: Equatable {
    enum Role: Equatable {
        case primary, secondary, quiet
    }

    let choice: RequestChoice
    let title: String
    /// What VoiceOver says: the answer and what it answers.
    let accessibilityLabel: String
    let role: Role
    var toolTip: String?
    var isEnabled = true
}

enum RequestChoices {
    /// "wants to run" for a command, "wants WebFetch" for another tool:
    /// short, so that the tool's name survives a long agent name.
    static func permissionVerb(toolName: String) -> String {
        toolName == "Bash" ? "wants to run" : "wants \(toolName)"
    }

    /// Deny, then Allow: macOS order, the approving action last.
    static func permission(_ approval: SidebarPermissionApproval) -> [RequestButton] {
        let description = "\(approval.toolName): \(approval.text)"
        return [
            RequestButton(choice: .permission(.deny), title: "Deny", accessibilityLabel: "Deny \(description)", role: .secondary),
            RequestButton(choice: .permission(.allow), title: "Allow", accessibilityLabel: "Allow once \(description)", role: .primary),
        ]
    }

    /// The command's tooltip: the terminal has more answers.
    static func permissionToolTip(_ approval: SidebarPermissionApproval) -> String {
        "\(approval.toolName): \(approval.text) — answer in the terminal for more options"
    }

    /// What VoiceOver says of the command.
    static func permissionRequestLabel(_ approval: SidebarPermissionApproval) -> String {
        "\(approval.toolName) permission request: \(approval.text)"
    }

    /// What stands in for the buttons while a decision travels or after it
    /// failed; nil while the request is open.
    static func permissionStatus(_ display: PermissionApprovalTicket.Display) -> String? {
        switch display {
        case .open: return nil
        case .sending(let behavior): return behavior == .allow ? "Allowing…" : "Denying…"
        case .undelivered: return "Not delivered — answer in the terminal"
        }
    }

    /// Reply…, then No and Yes for a yes-or-no question, Yes last.
    static func turn(_ question: SidebarTurnQuestion) -> [RequestButton] {
        var buttons = [
            RequestButton(choice: .turn(.reply), title: "Reply…", accessibilityLabel: "Reply to: \(question.text)", role: .secondary),
        ]
        if question.isYesNo {
            buttons.append(RequestButton(
                choice: .turn(.no), title: "No", accessibilityLabel: "Answer no to: \(question.text)", role: .secondary
            ))
            buttons.append(RequestButton(
                choice: .turn(.yes), title: "Yes", accessibilityLabel: "Answer yes to: \(question.text)", role: .primary
            ))
        }
        return buttons
    }

    /// Dismiss under a turn's question.
    static let dismissTurn = dismiss(.turn(.dismiss), "Claude still waits at its prompt.")

    /// Dismiss under a Mission question.
    static let dismissMission = dismiss(.mission(.dismiss), "Its agent isn’t told, and you can still answer it from the open row.")

    /// Answers nothing: the question leaves the row.
    private static func dismiss(_ choice: RequestChoice, _ whatStays: String) -> RequestButton {
        RequestButton(
            choice: choice, title: "Dismiss", accessibilityLabel: "Dismiss this question without answering it",
            role: .quiet, toolTip: "Take this question off the row without answering it. \(whatStays)"
        )
    }

    /// Review… apart, then Not Now and the yes, which needs a tick; without a line to tick, no yes.
    static func ask(_ card: AskCard) -> [RequestButton] {
        let ticked = card.ticked.lines
        let review = card.review.map {
            RequestButton(choice: .ask(.review), title: $0, accessibilityLabel: "\($0) \(card.question)", role: .quiet)
        }
        let yes = card.lines.allSatisfy { $0.button != nil } ? nil : RequestButton(
            choice: .ask(.yes), title: card.yes, accessibilityLabel: "\(card.yes) \(ticked.map(\.title).joined(separator: ", "))",
            role: .primary, isEnabled: !ticked.isEmpty
        )
        let no = RequestButton(choice: .ask(.no), title: "Not Now", accessibilityLabel: "Not Now: \(card.question)", role: .secondary)
        return [review, no, yes].compactMap(\.self)
    }

    static func missionReply(_ question: SidebarMissionQuestion) -> RequestButton {
        RequestButton(choice: .mission(.reply), title: "Reply…", accessibilityLabel: "Reply to: \(question.text)", role: .secondary)
    }

    /// Sends `recommendation` as the user's answer.
    static func missionAccept(_ recommendation: String) -> RequestButton {
        RequestButton(
            choice: .mission(.accept), title: "Accept", accessibilityLabel: "Accept the recommendation: \(recommendation)", role: .primary
        )
    }
}

/// The rows' arming (`SidebarApprovalButtonArming`) for the glass
/// interface's requests: an answer's button takes a click only once it has
/// sat at the same place for `SidebarView.approvalArmingDelay`, so that a
/// request that arrives, moves up or takes another's place never takes a
/// click aimed at what was there.
@MainActor
final class RequestArming {
    private var arming: [String: SidebarApprovalButtonArming] = [:]
    private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// After a layout: every answer's button by key, in its container's
    /// coordinates.
    func refresh(_ frames: [String: NSRect]) {
        arming = SidebarApprovalButtonArming.rearmed(arming, frames: frames, now: now())
    }

    /// The list scrolled under a still pointer.
    func restartAll() {
        arming = SidebarApprovalButtonArming.restarted(arming, now: now())
    }

    func isArmed(_ key: String) -> Bool {
        arming[key].map { now() >= $0.armedAt } ?? false
    }

    /// Where `button` is: on screen while it has a window, so that a move of
    /// its panel or its window counts; else in `container`.
    static func place(of button: NSView, in container: NSView) -> NSRect {
        button.rectOnScreen ?? container.convert(button.bounds, from: button)
    }

    /// Has `observer` hear `window` move (and nothing else's): its answers
    /// slide with it.
    static func observeMoves(of window: NSWindow?, by observer: NSObject, selector: Selector) {
        NotificationCenter.default.removeObserver(observer, name: NSWindow.didMoveNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(observer, selector: selector, name: NSWindow.didMoveNotification, object: window)
    }
}
