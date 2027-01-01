import AppKit

/// The buttons under a question on its row: its answers, the last at the
/// right edge, and at their left a quiet Dismiss, which answers nothing.
/// Dismiss goes under them where a narrow row can't hold them all.
@MainActor
struct SidebarQuestionButtons {
    private typealias Metrics = SidebarExpandedMetrics

    let answers: [RequestButton]
    let dismiss: RequestButton

    private static func view(_ choice: RequestButton) -> SidebarBadgeView {
        let button = switch choice.role {
        case .primary: SidebarActionButton.primary(choice.title, label: choice.accessibilityLabel)
        case .secondary: SidebarActionButton.secondary(choice.title, label: choice.accessibilityLabel)
        case .quiet: SidebarActionButton.quiet(choice.title, label: choice.accessibilityLabel)
        }
        if let toolTip = choice.toolTip { button.toolTip = toolTip }
        // A lone "No" would be a small target.
        button.frame.size = NSSize(width: max(button.fittingWidth, 38), height: Metrics.buttonHeight)
        return button
    }

    func height(width: CGFloat) -> CGFloat {
        let answers = answers.reduce(0) { $0 + Self.view($1).frame.width + Metrics.buttonGap }
        return Self.view(dismiss).frame.width - Metrics.buttonPaddingX + Metrics.labelInset + answers <= width
            ? Metrics.buttonHeight : 2 * Metrics.buttonHeight + Metrics.buttonGap
    }

    func render(
        x: CGFloat, width: CGFloat, bottom: CGFloat, workspaceIndex: Int, region: (RequestChoice) -> SidebarHitRegion?
    ) -> SidebarApprovalBlockRenderer.Result {
        let height = height(width: width)
        var views: [NSView] = [], hitAreas: [SidebarHitArea] = [], buttons: [String: SidebarBadgeView] = [:]
        func add(_ button: SidebarBadgeView, _ choice: RequestButton, reach: CGFloat) {
            views.append(button)
            guard let region = region(choice.choice) else { return }
            if let key = SidebarView.armedButtonKey(for: region) { buttons[key] = button }
            hitAreas.append(SidebarHitArea(frame: button.frame.insetBy(dx: -reach, dy: -3), region: region))
        }
        var right = x + width
        for choice in answers.reversed() {
            let button = Self.view(choice)
            button.frame.origin = NSPoint(x: right - button.frame.width, y: bottom + height - Metrics.buttonHeight)
            right = button.frame.minX - Metrics.buttonGap
            add(button, choice, reach: 3)
        }
        // Its word starts where the question's lines do.
        let quiet = Self.view(dismiss)
        quiet.frame.origin = NSPoint(x: x + Metrics.labelInset - Metrics.buttonPaddingX, y: bottom)
        add(quiet, dismiss, reach: 0)
        // Between the buttons a click does nothing. On the question it is
        // the row's: it selects the task, as on any line.
        let area = NSRect(x: x, y: bottom - 3, width: width, height: height + 6)
        hitAreas.append(SidebarHitArea(frame: area, region: .actionBlock(workspaceIndex: workspaceIndex)))
        return SidebarApprovalBlockRenderer.Result(views: views, hitAreas: hitAreas, buttons: buttons)
    }
}
