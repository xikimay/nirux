import AppKit

/// A kept agent's first question to another, under its row: what it asks,
/// what goes with it, and what Allow lets go next time, over Not Now and
/// Allow, which arm like Allow / Deny.
@MainActor
struct SidebarTalkBlockRenderer {
    let consent: SidebarTalkConsent
    let workspaceIndex: Int
    /// Left edge and width of the card's content.
    let x: CGFloat
    let width: CGFloat
    let top: CGFloat

    static var height: CGFloat { 3 * SidebarExpandedMetrics.actionLineHeight + SidebarExpandedMetrics.buttonHeight }

    /// Its lines, a label and its words.
    static func lines(of consent: SidebarTalkConsent) -> [(label: String, words: String)] {
        [
            ("About", consent.subject),
            ("Shares", consent.fields ?? "the subject alone"),
            ("After Allow", "it asks “\(consent.answerer)” without this card")
        ]
    }

    static func toolTip(of consent: SidebarTalkConsent) -> String {
        "Allow lets this question go to “\(consent.answerer)”, and the next ones from “\(consent.asker)” to it without this card, "
            + "until you choose \(NiruxShellView.stopLettingAskTitle(consent.asker, consent.answerer)) in its menu. "
            + "Not Now ends this question: “\(consent.asker)” is told, and its next question to “\(consent.answerer)” shows this card again."
    }

    func render() -> SidebarApprovalBlockRenderer.Result {
        let metrics = SidebarExpandedMetrics.self
        let toolTip = Self.toolTip(of: consent)
        func text(_ words: String, _ color: NSColor) -> NSTextField {
            let field = NSTextField(labelWithString: words)
            field.font = Theme.Font.caption
            field.textColor = color
            field.lineBreakMode = .byTruncatingTail
            field.toolTip = toolTip
            return field
        }
        let lines = Self.lines(of: consent)
        let labels = lines.map { text($0.label, Theme.Color.textTertiary) }
        let wordsX = x + (labels.map { ceil($0.intrinsicContentSize.width) }.max() ?? 0) + 8
        var views: [NSView] = []
        for (index, line) in lines.enumerated() {
            let y = top - CGFloat(index + 1) * metrics.actionLineHeight
            labels[index].frame = NSRect(x: x, y: y, width: wordsX - x, height: metrics.actionLineHeight)
            let words = text(line.words, Theme.Color.textSecondary)
            words.frame = NSRect(x: wordsX, y: y, width: max(0, x + width - wordsX), height: metrics.actionLineHeight)
            views += [labels[index], words]
        }
        var hitAreas: [SidebarHitArea] = []
        var buttons: [String: SidebarBadgeView] = [:]
        let bottom = top - 3 * metrics.actionLineHeight - metrics.buttonHeight
        var right = x + width
        for allows in [true, false] {
            let button = allows
                ? SidebarActionButton.primary("Allow", label: "Allow \(consent.asker) to ask \(consent.answerer)")
                : SidebarActionButton.secondary("Not Now", label: "Not now: \(consent.asker) doesn't ask \(consent.answerer)")
            button.frame = NSRect(x: right - button.fittingWidth, y: bottom, width: button.fittingWidth, height: metrics.buttonHeight)
            button.toolTip = toolTip
            right = button.frame.minX - metrics.buttonGap
            views.append(button)
            let region = SidebarHitRegion.talkChoice(workspaceIndex: workspaceIndex, questionID: consent.questionID, allows: allows)
            if let key = SidebarView.armedButtonKey(for: region) { buttons[key] = button }
            hitAreas.append(SidebarHitArea(frame: button.frame.insetBy(dx: -3, dy: -3), region: region))
        }
        // Between the buttons a click does nothing.
        let buttonsLine = NSRect(x: x, y: bottom - 3, width: width, height: metrics.buttonHeight + 6)
        hitAreas.append(SidebarHitArea(frame: buttonsLine, region: .actionBlock(workspaceIndex: workspaceIndex)))
        return SidebarApprovalBlockRenderer.Result(views: views, hitAreas: hitAreas, buttons: buttons)
    }
}
