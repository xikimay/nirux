import AppKit

/// A kept agent's first question to another, under its row: what it asks
/// about and the fields it shares, each under its heading as a Mission's
/// recommendation is, what Allow also lets go, then Not Now and Allow,
/// which arm like Allow / Deny.
@MainActor
struct SidebarTalkBlockRenderer {
    typealias Metrics = SidebarExpandedMetrics

    let consent: SidebarTalkConsent
    let workspaceIndex: Int
    /// Left edge and width of the card's content.
    let x: CGFloat
    let width: CGFloat
    let top: CGFloat

    /// Its lines, each its most lines and its hanging indent: the subject
    /// and the fields whole (the user reads every word that crosses), then
    /// the note.
    private static func lines(of consent: SidebarTalkConsent) -> [(text: NSAttributedString, maxLines: Int, indent: CGFloat)] {
        func headed(_ heading: String, _ words: String) -> NSAttributedString {
            let text = NSMutableAttributedString(string: heading + "\t", attributes: [
                .font: Metrics.questionFont, .foregroundColor: Theme.Color.textTertiary,
            ])
            text.append(NSAttributedString(string: words, attributes: [.font: Metrics.questionFont, .foregroundColor: Theme.Color.textPrimary]))
            return text
        }
        let note = NSAttributedString(string: "Allow also lets its next questions to \(consent.answerer) go without this card.", attributes: [
            .font: Theme.Font.caption, .foregroundColor: Theme.Color.textTertiary,
        ])
        return [(headed("About", consent.subject), .max, indent), (headed("Shares", consent.fields ?? "the subject alone"), .max, indent), (note, 2, 0)]
    }

    /// Where the words start, past the widest heading.
    private static var indent: CGFloat {
        ["About", "Shares"].map { ceil(($0 as NSString).size(withAttributes: [.font: Metrics.questionFont]).width) }.max()! + 8
    }

    private static func heights(of consent: SidebarTalkConsent, width: CGFloat) -> [CGFloat] {
        lines(of: consent).map {
            SidebarWrappedText.height(
                SidebarWrappedText.wrapping($0.text, lineHeight: Metrics.questionLineHeight, indent: $0.indent), width: width,
                lineHeight: Metrics.questionLineHeight, maxLines: $0.maxLines
            )
        }
    }

    static func height(of consent: SidebarTalkConsent, width: CGFloat) -> CGFloat {
        heights(of: consent, width: width).reduce(0, +) + 2 * Metrics.actionRowGap + Metrics.buttonHeight
    }

    static func toolTip(of consent: SidebarTalkConsent) -> String {
        "Allow lets this question go to “\(consent.answerer)”, and the next ones from “\(consent.asker)” to it without this card, "
            + "until you choose \(NiruxShellView.stopLettingAskTitle(consent.asker, consent.answerer)) in its menu. "
            + "Not Now ends this question: “\(consent.asker)” is told, and its next question to “\(consent.answerer)” shows this card again."
    }

    func render() -> SidebarApprovalBlockRenderer.Result {
        let toolTip = Self.toolTip(of: consent)
        var views: [NSView] = []
        var y = top
        for (line, height) in zip(Self.lines(of: consent), Self.heights(of: consent, width: width)) {
            // The note stands apart from what goes.
            if line.indent == 0 { y -= Metrics.actionRowGap }
            let label = SidebarWrappedText.label(line.text, lineHeight: Metrics.questionLineHeight, maxLines: line.maxLines, indent: line.indent)
            label.frame = NSRect(x: x, y: y - height, width: width, height: height)
            label.toolTip = toolTip
            views.append(label)
            y -= height
        }
        var hitAreas: [SidebarHitArea] = []
        var buttons: [String: SidebarBadgeView] = [:]
        let bottom = y - Metrics.actionRowGap - Metrics.buttonHeight
        var right = x + width
        for allows in [true, false] {
            let button = allows
                ? SidebarActionButton.primary("Allow", label: "Allow \(consent.asker) to ask \(consent.answerer)")
                : SidebarActionButton.secondary("Not Now", label: "Not now: \(consent.asker) doesn't ask \(consent.answerer)")
            button.frame = NSRect(x: right - button.fittingWidth, y: bottom, width: button.fittingWidth, height: Metrics.buttonHeight)
            button.toolTip = toolTip
            right = button.frame.minX - Metrics.buttonGap
            views.append(button)
            let region = SidebarHitRegion.talkChoice(workspaceIndex: workspaceIndex, questionID: consent.questionID, allows: allows)
            if let key = SidebarView.armedButtonKey(for: region) { buttons[key] = button }
            hitAreas.append(SidebarHitArea(frame: button.frame.insetBy(dx: -3, dy: -3), region: region))
        }
        // Between the buttons a click does nothing.
        let buttonsLine = NSRect(x: x, y: bottom - 3, width: width, height: Metrics.buttonHeight + 6)
        hitAreas.append(SidebarHitArea(frame: buttonsLine, region: .actionBlock(workspaceIndex: workspaceIndex)))
        return SidebarApprovalBlockRenderer.Result(views: views, hitAreas: hitAreas, buttons: buttons)
    }
}
