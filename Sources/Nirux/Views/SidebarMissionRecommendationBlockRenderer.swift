import AppKit

/// The block of a Mission question that waits on the user: the question,
/// what its child recommends under a heading (what it needs, for an access
/// question), then Dismiss, Reply…, and Accept when the user may send the
/// recommendation as the answer. They arm like
/// Allow / Deny: Accept answers for the user.
@MainActor
struct SidebarMissionRecommendationBlockRenderer {
    typealias Metrics = SidebarExpandedMetrics

    let question: SidebarMissionQuestion
    let workspaceIndex: Int
    let columnIndex: Int
    /// Left edge and width of the card's content.
    let x: CGFloat
    let width: CGFloat
    let top: CGFloat

    static let maxLines = 4

    /// "Recommended  <text>": the heading grey, the text as a question's.
    static func text(_ question: SidebarMissionQuestion) -> NSAttributedString {
        let text = NSMutableAttributedString(string: question.recommendationTitle, attributes: [
            .font: Metrics.questionFont, .foregroundColor: Theme.SidebarColor.textOnPane,
        ])
        text.append(SidebarColumnChip.spacer(6))
        text.append(NSAttributedString(string: question.recommendation ?? "", attributes: [
            .font: Metrics.questionFont, .foregroundColor: Theme.Color.textPrimary,
        ]))
        return text
    }

    static func textHeight(_ question: SidebarMissionQuestion, width: CGFloat) -> CGFloat {
        SidebarWrappedText.height(text(question), width: width, lineHeight: Metrics.questionLineHeight, maxLines: maxLines)
    }

    static func height(of question: SidebarMissionQuestion, width: CGFloat) -> CGFloat {
        let recommended = question.recommendation == nil ? 0 : textHeight(question, width: width) + Metrics.actionRowGap
        return SidebarQuestionText.questionHeight(question.text, width: width) + Metrics.actionRowGap + recommended
            + buttons(question, width: width).height(width: width)
    }

    /// Accept only when the block shows the recommendation whole: Accept
    /// sends it all, and the popover has it.
    static func buttons(_ question: SidebarMissionQuestion, width: CGFloat) -> SidebarQuestionButtons {
        let whole = SidebarWrappedText.height(text(question), width: width, lineHeight: Metrics.questionLineHeight, maxLines: .max)
        let accept = textHeight(question, width: width) >= whole ? question.acceptableRecommendation.map(RequestChoices.missionAccept) : nil
        return SidebarQuestionButtons(
            answers: [RequestChoices.missionReply(question), accept].compactMap(\.self), dismiss: RequestChoices.dismissMission
        )
    }

    func render() -> SidebarApprovalBlockRenderer.Result {
        let height = Self.height(of: question, width: width)
        let asked = SidebarQuestionText.questionLabel(question.text)
        let askedHeight = SidebarQuestionText.questionHeight(question.text, width: width)
        asked.frame = NSRect(x: x, y: top - askedHeight, width: width, height: askedHeight)
        var views: [NSView] = [asked]
        if question.recommendation != nil {
            let label = SidebarWrappedText.label(Self.text(question), lineHeight: Metrics.questionLineHeight, maxLines: Self.maxLines)
            let textHeight = Self.textHeight(question, width: width)
            label.frame = NSRect(x: x, y: asked.frame.minY - Metrics.actionRowGap - textHeight, width: width, height: textHeight)
            label.toolTip = question.recommendationLine
            label.setAccessibilityLabel(question.recommendationLine)
            views.append(label)
        }
        let buttons = Self.buttons(question, width: width).render(
            x: x, width: width, bottom: top - height, workspaceIndex: workspaceIndex
        ) { choice in
            guard case .mission(let answer) = choice else { return nil }
            return .missionAnswer(workspaceIndex: workspaceIndex, columnIndex: columnIndex, questionID: question.questionID, answer: answer)
        }
        return SidebarApprovalBlockRenderer.Result(views: views + buttons.views, hitAreas: buttons.hitAreas, buttons: buttons.buttons)
    }
}
