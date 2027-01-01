import Foundation

/// What a row says needs the user and they may put aside
/// (`NiruxShellView.dismiss`): the row stops saying it, nothing is
/// answered, and no agent is told.
enum SidebarDismissal: Hashable {
    /// The one asked at `askedAt`: a later one stays.
    case turnQuestion(columnID: UUID, askedAt: TimeInterval)
    case missionQuestion(id: String)
    /// A kept agent's, from before a relaunch.
    case restingQuestion(columnID: UUID)
    /// The pull request's follow-up, stopped for the reason `words` give.
    case followUpStop(workspaceID: String, words: String)
    /// The Lead runs with older options.
    case leadOptions(workspaceID: String)

    var isQuestion: Bool {
        switch self {
        case .turnQuestion, .missionQuestion, .restingQuestion: true
        case .followUpStop, .leadOptions: false
        }
    }
}

@MainActor
extension WorkspaceInfo {
    /// What its menu puts aside, by title. A column's own menu has that
    /// column's questions alone.
    func dismissals(ofColumn columnIndex: Int?) -> [(title: String, dismissals: [SidebarDismissal])] {
        let asking = columns.filter { columnIndex == nil || $0.index == columnIndex }
        var items = [(title: SidebarView.dismissQuestionTitle, dismissals: asking.flatMap(questions))]
        if columnIndex == nil {
            if case .stopped(let words)? = followUp {
                items.append((SidebarView.dismissFollowUpTitle, [.followUpStop(workspaceID: id, words: words)]))
            }
            if leadLaunchIssue == .olderOptions, !keepsOlderLeadOptions {
                items.append((SidebarView.dismissRelaunchTitle, [.leadOptions(workspaceID: id)]))
            }
        }
        return items.filter { !$0.dismissals.isEmpty }
    }

    /// Also while the card has no buttons to put Dismiss next to.
    private func questions(of column: ColumnInfo) -> [SidebarDismissal] {
        var questions: [SidebarDismissal] = []
        if let id = column.id, let askedAt = column.questionAskedAt { questions.append(.turnQuestion(columnID: id, askedAt: askedAt)) }
        if let question = column.missionQuestion, question.handOff != nil { questions.append(.missionQuestion(id: question.questionID)) }
        if isResident, let agent = column.deferredAgent, agent.asked != nil { questions.append(.restingQuestion(columnID: agent.columnID)) }
        return questions
    }
}
