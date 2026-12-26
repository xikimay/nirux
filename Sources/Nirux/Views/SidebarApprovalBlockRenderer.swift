import AppKit

/// The Allow / Deny block of a card whose column holds a permission
/// request (see `PermissionApproval`): the request's exact text, then the
/// buttons, the decision on its way, or its failure.
@MainActor
struct SidebarApprovalBlockRenderer {
    struct Result {
        let views: [NSView]
        /// The buttons, then the whole block (inert): first match wins.
        let hitAreas: [SidebarHitArea]
        /// Keyed by `SidebarHoverTarget.approvalButtonKey`.
        let buttons: [String: SidebarBadgeView]
    }

    let approval: SidebarPermissionApproval
    let workspaceIndex: Int
    let columnIndex: Int
    /// Left edge and width of the card's content.
    let x: CGFloat
    let width: CGFloat
    let top: CGFloat

    func render() -> Result {
        let metrics = SidebarExpandedMetrics.self
        let height = metrics.approvalBlockHeight(for: approval, width: width)
        let blockFrame = NSRect(x: x, y: top - height, width: width, height: height)
        let boxWidth = width - metrics.labelInset
        let boxHeight = metrics.approvalBoxHeight(for: approval, width: boxWidth)
        let boxFrame = NSRect(x: x + metrics.labelInset, y: top - boxHeight, width: boxWidth, height: boxHeight)
        var views: [NSView] = [box(frame: boxFrame), requestText(in: boxFrame)]
        var hitAreas: [SidebarHitArea] = []
        var buttons: [String: SidebarBadgeView] = [:]

        let buttonsY = top - height
        switch approval.display {
        case .open:
            // macOS order (`RequestChoices`), the approving action last, at
            // the right edge.
            var right = x + width
            var placed: [(SidebarBadgeView, PermissionApproval.Behavior)] = []
            for choice in RequestChoices.permission(approval).reversed() {
                guard case .permission(let behavior) = choice.choice else { continue }
                let button = choice.role == .primary
                    ? SidebarActionButton.primary(choice.title, label: choice.accessibilityLabel)
                    : SidebarActionButton.secondary(choice.title, label: choice.accessibilityLabel)
                let buttonWidth = max(button.fittingWidth, 56)
                button.frame = NSRect(x: right - buttonWidth, y: buttonsY, width: buttonWidth, height: metrics.buttonHeight)
                right = button.frame.minX - metrics.buttonGap
                placed.insert((button, behavior), at: 0)
            }
            // Read left to right: Deny, then Allow.
            for (button, behavior) in placed {
                views.append(button)
                buttons[SidebarHoverTarget.approvalButtonKey(requestID: approval.requestID, behavior: behavior)] = button
                hitAreas.append(SidebarHitArea(
                    frame: button.frame.insetBy(dx: -3, dy: -3),
                    region: .permissionDecision(
                        workspaceIndex: workspaceIndex, columnIndex: columnIndex,
                        requestID: approval.requestID, behavior: behavior
                    )
                ))
            }
        case .sending:
            views.append(status(RequestChoices.permissionStatus(approval.display) ?? "", y: buttonsY, color: Theme.SidebarColor.textOnPane))
        case .undelivered:
            views.append(status(RequestChoices.permissionStatus(approval.display) ?? "", y: buttonsY, color: Theme.SidebarColor.textOnPane))
        }
        hitAreas.append(SidebarHitArea(frame: blockFrame, region: .actionBlock(workspaceIndex: workspaceIndex)))
        return Result(views: views, hitAreas: hitAreas, buttons: buttons)
    }

    private func box(frame: NSRect) -> NSView {
        let box = SidebarBackgroundView(frame: frame)
        box.wantsLayer = true
        box.layer?.cornerRadius = Theme.Radius.control
        box.layer?.backgroundColor = Theme.Color.canvas.withAlphaComponent(0.6).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = Theme.Color.line.cgColor
        return box
    }

    private func status(_ text: String, y: CGFloat, color: NSColor) -> NSTextField {
        let metrics = SidebarExpandedMetrics.self
        let status = NSTextField(labelWithString: text)
        status.font = Theme.Font.caption
        status.textColor = color
        status.lineBreakMode = .byTruncatingTail
        status.frame = NSRect(
            x: x, y: y + (metrics.buttonHeight - metrics.actionLineHeight) / 2, width: width, height: metrics.actionLineHeight
        )
        return status
    }

    /// Every character, split only into fixed-width lines.
    private func requestText(in box: NSRect) -> NSTextField {
        let metrics = SidebarExpandedMetrics.self
        let lines = metrics.approvalLines(approval.text, width: box.width)
        let text = NSTextField(labelWithAttributedString: Self.attributedLines(lines))
        text.maximumNumberOfLines = lines.count
        let inset = metrics.approvalBoxPaddingX - metrics.labelInset
        text.frame = box.insetBy(dx: inset, dy: metrics.approvalBoxPaddingY)
        text.toolTip = RequestChoices.permissionToolTip(approval)
        text.setAccessibilityLabel(RequestChoices.permissionRequestLabel(approval))
        return text
    }

    /// The wrapped lines, with a space at either end of a line drawn as a
    /// dim "␣": a line break must never hide one (`rm -rf ./old *` split
    /// after `old` would otherwise read as `old*`). The text is printable
    /// ASCII (`AgentToolInput.isExactDisplay`), so the mark can't be
    /// mistaken for part of it.
    static func attributedLines(_ lines: [String]) -> NSAttributedString {
        let metrics = SidebarExpandedMetrics.self
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = metrics.approvalLineHeight
        paragraph.maximumLineHeight = metrics.approvalLineHeight
        paragraph.lineBreakMode = .byClipping
        let base: [NSAttributedString.Key: Any] = [
            .font: metrics.approvalFont,
            .foregroundColor: Theme.Color.textPrimary,
            .paragraphStyle: paragraph
        ]
        var mark = base
        mark[.foregroundColor] = Theme.SidebarColor.textOnPane
        let markSpace = NSAttributedString(string: "\u{2423}", attributes: mark)
        let newline = NSAttributedString(string: "\n", attributes: base)
        let result = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { result.append(newline) }
            guard !line.isEmpty else { continue }
            var start = line.startIndex
            var end = line.endIndex
            let leadingSpace = line[start] == " "
            if leadingSpace {
                result.append(markSpace)
                start = line.index(after: start)
            }
            let trailingSpace = start < end && line[line.index(before: end)] == " "
            if trailingSpace {
                end = line.index(before: end)
            }
            if start < end {
                result.append(NSAttributedString(string: String(line[start..<end]), attributes: base))
            }
            if trailingSpace {
                result.append(markSpace)
            }
        }
        return result
    }
}
