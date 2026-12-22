import AppKit

/// The block of a task near its agent's plan limit: when it stops or comes
/// back on a line, then its one button, which arms like Allow / Deny.
@MainActor
struct SidebarHandoffBlockRenderer {
    let offer: SidebarHandoffOffer
    let title: String
    let workspaceIndex: Int
    /// Left edge and width of the card's content.
    let x: CGFloat
    let width: CGFloat
    let top: CGFloat
    let now: Date

    func render() -> SidebarApprovalBlockRenderer.Result {
        let metrics = SidebarExpandedMetrics.self
        let line = NSTextField(labelWithString: offer.caption(now: now.timeIntervalSince1970, calendar: .current))
        line.font = Theme.Font.caption
        line.textColor = Theme.SidebarColor.textSecondary
        line.lineBreakMode = .byTruncatingTail
        line.toolTip = offer.toolTip
        line.frame = NSRect(x: x, y: top - metrics.actionLineHeight, width: width, height: metrics.actionLineHeight)
        let button = SidebarActionButton.secondary(offer.button, label: offer.accessibilityLabel(of: title))
        button.toolTip = offer.toolTip
        button.setAccessibilityHelp(offer.toolTip)
        let bottom = line.frame.minY - metrics.buttonHeight
        let buttonWidth = min(button.fittingWidth, width)
        button.frame = NSRect(x: x + width - buttonWidth, y: bottom, width: buttonWidth, height: metrics.buttonHeight)
        return SidebarApprovalBlockRenderer.Result(
            views: [line, button],
            hitAreas: [
                SidebarHitArea(frame: button.frame.insetBy(dx: -3, dy: -3), region: .handoffOffer(workspaceIndex: workspaceIndex, offer: offer)),
                SidebarHitArea(
                    frame: NSRect(x: x, y: bottom - 3, width: width, height: metrics.buttonHeight + 6),
                    region: .actionBlock(workspaceIndex: workspaceIndex)
                )
            ],
            buttons: [SidebarHoverTarget.handoffButtonKey(offer: offer): button]
        )
    }
}
