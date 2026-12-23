import AppKit

/// A column chip on a card's third line: the column's icon, then what it
/// is doing. Clicking it focuses the column; a restored agent's chip is its
/// Resume button.
@MainActor
struct SidebarColumnChip {
    enum Style { case plain, focused, waiting, error, resume }

    let column: ColumnInfo
    let style: Style
    let text: NSAttributedString
    let width: CGFloat
    let toolTip: String
    let accessibilityLabel: String

    init(_ column: ColumnInfo) {
        self.column = column
        let attention = column.attention
        style = Self.style(of: column)
        let color = Self.color(of: style)

        let font = Theme.Font.caption
        let text = NSMutableAttributedString()
        if let icon = SidebarRenderer.columnIcon(for: column, color: color) {
            text.append(Self.attachment(icon, side: 12, font: font))
        }
        // Unsaved changes: the editor tab bar's dot.
        if column.isEditor, column.editorIsDirty {
            text.append(Self.spacer())
            text.append(Self.attachment(SidebarRenderer.dot(Theme.Color.textPrimary, diameter: 5), side: 5, font: font))
        }
        var status: String?
        if column.deferredAgent != nil {
            status = "paused"
            text.append(Self.spacer())
            text.append(NSAttributedString(string: "Resume", attributes: [.font: font, .foregroundColor: color]))
        } else if let attention, let label = column.attentionLabel {
            status = label
            text.append(Self.spacer())
            text.append(NSAttributedString(string: label, attributes: [
                .font: font, .foregroundColor: attention == .finished ? Theme.SidebarColor.textSecondary : color
            ]))
        } else if column.agentStatus == .working {
            status = ["working", column.elapsedDisplay].compactMap { $0 }.joined(separator: " ")
            text.append(Self.spacer())
            text.append(Self.attachment(SidebarRenderer.dot(Theme.Color.working, diameter: 6), side: 6, font: font))
            if let elapsed = column.elapsedDisplay {
                text.append(Self.spacer())
                text.append(NSAttributedString(string: elapsed, attributes: [.font: font, .foregroundColor: color]))
            }
        }
        self.text = text
        width = ceil(text.size().width) + SidebarExpandedMetrics.chipPaddingX * 2

        var name = SidebarRenderer.columnName(column)
        if column.isEditor, column.editorIsDirty { name += " · unsaved" }
        if let status { name += " · \(status)" }
        toolTip = [name, SidebarRenderer.attentionTooltip(for: column)].compactMap { $0 }.joined(separator: "\n")
        accessibilityLabel = column.isFocused ? "\(name), focused" : name
    }

    private static func style(of column: ColumnInfo) -> Style {
        if column.deferredAgent != nil { return .resume }
        switch column.attention {
        case .waiting?: return .waiting
        case .error?: return .error
        case .finished?, nil: return column.isFocused ? .focused : .plain
        }
    }

    private static func color(of style: Style) -> NSColor {
        switch style {
        case .plain: return Theme.SidebarColor.textSecondary
        case .focused: return Theme.Color.textPrimary
        case .waiting: return Theme.SidebarColor.waiting
        case .error: return Theme.SidebarColor.error
        case .resume: return Theme.SidebarColor.accent
        }
    }

    var fillColor: NSColor {
        switch style {
        case .plain: return Theme.Color.fillHover
        case .focused: return Theme.Color.fillSelected
        case .waiting: return Theme.Color.tint(Theme.SidebarColor.waiting, 0.16)
        case .error: return Theme.Color.tint(Theme.SidebarColor.error, 0.15)
        case .resume: return Theme.Color.tint(Theme.SidebarColor.accent, 0.16)
        }
    }

    /// An image sitting on the text line, centered on its cap height. The
    /// run carries the line's font: a fontless one would make the line
    /// taller and clip its descenders.
    static func attachment(_ image: NSImage, side: CGFloat, font: NSFont) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = image
        let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1
        let height = min(side, side / max(aspect, 1))
        attachment.bounds = CGRect(
            x: 0, y: (font.capHeight - height) / 2, width: height * aspect, height: height
        )
        return withFont(NSAttributedString(attachment: attachment), font)
    }

    /// Four points between a chip's parts.
    static func spacer(_ width: CGFloat = Theme.Space.xs, font: NSFont = Theme.Font.caption) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: NSSize(width: width, height: 1))
        attachment.bounds = CGRect(x: 0, y: 0, width: width, height: 1)
        return withFont(NSAttributedString(attachment: attachment), font)
    }

    private static func withFont(_ text: NSAttributedString, _ font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        result.addAttribute(.font, value: font, range: NSRange(location: 0, length: result.length))
        return result
    }
}

/// A link at the right end of a card's third line.
@MainActor
struct SidebarCardLink {
    let text: NSAttributedString
    let width: CGFloat
    let url: String
    let toolTip: String

    init(text: NSAttributedString, url: String, toolTip: String) {
        self.text = text
        width = ceil(text.size().width)
        self.url = url
        self.toolTip = toolTip
    }
}

/// Shared by the row renderer and `SidebarExpandedMetrics.workspaceHeight`.
@MainActor
struct SidebarCardLayout {
    typealias Metrics = SidebarExpandedMetrics

    struct ChipPlacement {
        let chip: SidebarColumnChip
        /// From the chip rows' left edge (`indentX`).
        let x: CGFloat
    }

    let workspace: WorkspaceInfo
    let sidebarWidth: CGFloat
    /// One line: an archived row's, or the day plan's (`isPlanLine`).
    let isCompact: Bool
    /// A task in the day plan's list, on its title's line with its steps' bar.
    let isPlanLine: Bool
    let state: SidebarCardState
    let summary: SidebarRowSummary
    /// The Lead's or a kept agent's glass character, where its line is one of the agents' pane.
    let figure: GlassFigure?
    let characterState: CharacterState
    /// A kept agent's line with nothing to read or press: its name, and at its right its wake or that it works.
    let isClosed: Bool
    /// The selected row's columns line, right end, left to right: the
    /// changes, PR feedback, the pull request, its checks. Empty on other
    /// rows.
    let links: [SidebarCardLink]
    let chipRows: [[ChipPlacement]]
    let actions: [SidebarCardAction]
    let goal: String?
    let step: SidebarTaskStep
    let stepTitle: String
    let stepWidth: CGFloat
    /// The step's badge and the gap after it; 0 on a glass line, which shows none.
    let stepSpace: CGFloat
    /// The status line as the row prints it: whole, or cut after a whole word where it has no room.
    let statusText: NSAttributedString
    /// Every word of a status line the row prints cut, for VoiceOver; nil on a line printed whole.
    let uncutStatus: String?
    /// A kept agent's selected row, over its status: its last wake, then what it keeps an eye on.
    let agentLines: [AgentLine]

    /// Whole, or cut after a whole word past `limit` lines.
    struct AgentLine {
        static let limit = 2
        let text: NSAttributedString
        let whole: String
        let isCut: Bool
        let lineCount: Int

        @MainActor init(_ whole: NSAttributedString, width: CGFloat) {
            let cut = SidebarWrappedText.cutAtWord(whole, width: width, lineHeight: Metrics.statusRowHeight, maxLines: Self.limit)
            text = cut ?? whole
            self.whole = whole.string
            isCut = cut != nil
            lineCount = SidebarWrappedText.lineCount(text, width: width, lineHeight: Metrics.statusRowHeight, maxLines: Self.limit)
        }
    }
    /// Its last wake's turn is over and its row wasn't opened since: a dot after its name.
    let showsNewDot: Bool
    @MainActor struct Block {
        let text: NSAttributedString
        let textHeight: CGFloat
        let height: CGFloat

        init(_ cause: String, width: CGFloat, active: Bool) {
            text = NSAttributedString(string: cause, attributes: [.font: Theme.Font.body, .foregroundColor: Theme.Color.textPrimary])
            textHeight = SidebarWrappedText.height(text, width: width, lineHeight: Metrics.statusRowHeight, maxLines: .max)
            height = textHeight + Theme.Space.sm * 3 + (active ? 0 : 26)
        }
    }

    let block: Block?
    let statusBelowStep: Bool
    let statusLineLimit: Int
    let statusLineCount: Int
    /// The day plan steps' bar before the status line of an unselected row, or in the time's place on a plan line, with
    /// its gap; 0 without.
    let segmentsWidth: CGFloat
    /// The selected row's steps under its status line: "✓ N done", then each open one.
    let planStepLines: Int
    let height: CGFloat
    let pullLink: SidebarCardLink?
    let pullOnTitle: Bool
    let pullSpace: CGFloat

    private static func pullLink(_ workspace: WorkspaceInfo) -> SidebarCardLink? {
        guard let summary = workspace.pullSummary else { return nil }
        let count = summary.count == 1 ? "1 PR" : "\(summary.count) PRs"
        let reference = summary.currentIssue?.reference ?? summary.otherIssue?.reference ?? summary.references.first ?? count
        let extra = summary.references.count > 1 ? " +\(summary.references.count - 1)" : ""
        let issue = summary.currentIssue.map { "Current PR · " + $0.label }
            ?? summary.otherIssue.map { "Other PR · " + $0.label }
        let label = reference + extra + (issue == nil ? " ›" : " ! ›")
        let detail = ["Session Pull Requests"] + summary.references + [count, issue].compactMap { $0 }
        let text = NSAttributedString(string: label, attributes: [
            .font: Theme.Font.captionEmphasized, .foregroundColor: issue == nil ? Theme.SidebarColor.accent : Theme.SidebarColor.error
        ])
        return SidebarCardLink(text: text, url: SidebarView.sessionPullsPrefix + workspace.id,
                               toolTip: detail.joined(separator: ", "))
    }

    init(workspace: WorkspaceInfo, sidebarWidth: CGFloat, now: Date) {
        self.workspace = workspace
        self.sidebarWidth = sidebarWidth
        isPlanLine = workspace.showsPlanLine
        isCompact = workspace.showsCompactRow || isPlanLine
        state = workspace.cardState
        let includesNextStep = isCompact || workspace.isLead
        var summary = workspace.rowSummary(includesNextStep: includesNextStep, now: now)
        // The selected row lists its steps: its line says what it said before them.
        if workspace.isActive, summary.isPlanStep, summary.mark == .idle {
            var plain = workspace
            plain.planSteps = []
            summary = plain.rowSummary(includesNextStep: includesNextStep, now: now)
        }
        self.summary = summary
        figure = isCompact ? nil : workspace.figure
        characterState = workspace.characterState(summary: summary)
        isClosed = figure != nil && !workspace.isLead && Self.isQuiet(workspace, summary: summary)
        textX = figure == nil ? Metrics.textX : Metrics.glassTextX
        paddingY = figure == nil ? Metrics.rowPaddingY : (Metrics.glassLineHeight - Metrics.titleRowHeight) / 2
        titleGap = figure == nil ? Metrics.statusGap : Metrics.glassTitleGap
        leadRowHeight = figure == nil ? Metrics.leadRowHeight : Metrics.glassLineHeight
        goal = isCompact || workspace.isLead || isClosed ? nil : WorkspaceInfo.oneRunOfWords(workspace.purpose)
        step = SidebarTaskStep(workspace)
        let number = workspace.prInfo.flatMap { $0.state == .closed ? nil : $0.number }
        stepTitle = step.rawValue + (number.map { " #\($0)" } ?? "")
        // The Lead's row is one line, columns and all: ⌘1…⌘9 reach them.
        let showsColumns = workspace.isActive && !isCompact && !workspace.isLead
        // A row asking the user (an approval) keeps its full width: the
        // request text is never cut.
        nestIndent = workspace.cardActions.allSatisfy(\.keepsIndent) ? Metrics.nestIndent * CGFloat(workspace.nestDepth) : 0
        let rowWidth = sidebarWidth - Metrics.workspaceInsetX - Metrics.cardPaddingX - textX - nestIndent
        // Too wide for the line: the diff goes first, then the feedback; the
        // pull request and its checks stay.
        var links = showsColumns ? Self.links(for: workspace) : []
        while links.count > 2, links.reduce(CGFloat(0), { $0 + $1.width }) + Self.linkGaps(links) > rowWidth {
            links.removeFirst()
        }
        self.links = links
        actions = isCompact ? [] : workspace.cardActions
        let badgeWidth = ceil(stepTitle.size(withAttributes: [.font: Theme.Font.captionEmphasized]).width) + 2 * Metrics.buttonPaddingX
        stepWidth = figure == nil ? min(badgeWidth, max(0, rowWidth)) : 0
        stepSpace = figure == nil ? stepWidth + Theme.Space.xs : 0
        let prefix = number.map { "#\($0) · " }
        let blocked = summary.mark == .blocked
        let cause = workspace.waitingTask?.line ?? workspace.blocker ?? summary.status.words
        block = blocked && workspace.showsBlocker ? Block(cause, width: rowWidth, active: workspace.isActive) : nil
        var phrase = block == nil ? summary.lineText : "Blocked"
        if figure != nil {
            // No badge says a glass line's step: its words stay whole.
            if summary.status.tone == .branch { phrase = "" }
        } else if summary.mark == .readyToMerge && step == .ready {
            phrase = (workspace.pullSummary?.count ?? 0) > 1 ? "" : "Checks passed"
        } else if summary.status.tone == .branch || (step == .merged && phrase == "Merged") { phrase = "" }
        // The step's badge says Merged already: "in your build" alone. A link stays on the line it was found on.
        else if step == .merged, summary.status.linkText == nil, phrase.hasPrefix("Merged · ") { phrase = String(phrase.dropFirst("Merged · ".count)) }
        else if let prefix, phrase.hasPrefix(prefix) { phrase = String(phrase.dropFirst(prefix.count)) }
        // A line that opens on the badge's number, and names no other, goes on without it.
        else if let number, phrase.hasPrefix("#\(number)"), phrase.filter({ $0 == "#" }).count == 1 {
            let rest = phrase.dropFirst("#\(number)".count)
            let words = rest.drop { $0.separatesWords }
            if words.startIndex != rest.startIndex, !words.isEmpty { phrase = String(words) }
        }
        // The selected row lists its steps, the current one marked.
        if workspace.isActive, summary.isPlanStep, summary.mark == .working { phrase = "Working" }
        let wholeStatus = SidebarWorkspaceCardRenderer.statusText(summary, shown: phrase)
        // Working on a step, or waiting at the user's: the bar says which.
        let showsBar = !workspace.planSteps.isEmpty && !workspace.isActive && !workspace.isLead && !isClosed
            && (isPlanLine || !isCompact && (summary.isPlanStep || summary.mark == .working))
        segmentsWidth = showsBar ? SidebarSegmentBar.width(count: workspace.planSteps.count) + Theme.Space.xs : 0
        let doneSteps = workspace.planSteps.filter(\.isDone).count
        planStepLines = workspace.isActive && !isCompact && !workspace.isLead && !workspace.planSteps.isEmpty
            ? (doneSteps > 0 ? 1 : 0) + workspace.planSteps.count - doneSteps : 0
        pullLink = Self.pullLink(workspace)
        let available = rowWidth - stepSpace - segmentsWidth
        pullSpace = pullLink.map { $0.width + Theme.Space.sm } ?? 0
        // Never displace an action or shorten a status that fits without the link.
        pullOnTitle = pullLink != nil && (isCompact || workspace.isLead || figure != nil || summary.status.action != nil
            || available - pullSpace < ceil(wholeStatus.size().width))
        let besideStep = available - (pullOnTitle ? 0 : pullSpace)
        // The bar stays beside the badge, its step cut: the selected row lists it whole.
        let circling = summary.mark == .working && workspace.circlingColumn != nil
        statusBelowStep = figure == nil && segmentsWidth == 0 && summary.mark == .working && (workspace.isActive || circling)
            && SidebarWrappedText.lineCount(wholeStatus, width: max(1, besideStep), lineHeight: Metrics.statusRowHeight, maxLines: 2) > 1
        // A kept agent's wake is read whole too: its reason ends the line.
        statusLineLimit = [.needsYou, .error, .blocked, .asking].contains(summary.mark) || summary.saysWake || circling
            ? summary.statusLineLimit(isSelected: workspace.isActive) : 1
        let statusWidth = max(1, statusBelowStep ? rowWidth : besideStep)
        // A link is pressed on its words, and a branch is one word: the label cuts those.
        let showsStatus = !isCompact && !workspace.isLead && !isClosed
        let cutStatus = showsStatus && summary.status.linkText == nil && summary.status.tone != .branch
            ? SidebarWrappedText.cutAtWord(wholeStatus, width: statusWidth, lineHeight: Metrics.statusRowHeight, maxLines: statusLineLimit)
            : nil
        statusText = cutStatus ?? wholeStatus
        uncutStatus = cutStatus == nil ? nil : wholeStatus.string
        let last = workspace.last.map { ($0.line, $0.words == nil ? Theme.SidebarColor.textSecondary : Theme.Color.textPrimary) }
        let watch = workspace.watch.map { ($0, Theme.SidebarColor.textSecondary) }
        agentLines = (workspace.isActive ? [last, watch] : []).compactMap { $0 }.map { line, color in
            AgentLine(NSAttributedString(string: line, attributes: [.font: Theme.Font.body, .foregroundColor: color]), width: max(1, rowWidth))
        }
        showsNewDot = workspace.last?.isNew == true && !workspace.isActive
        // A glass line with nothing to say under its name has no blank line there.
        statusLineCount = isClosed || (figure != nil && statusText.length == 0) ? 0
            : isCompact || workspace.isLead || statusLineLimit == 1 ? 1 : SidebarWrappedText.lineCount(
                statusText, width: statusWidth, lineHeight: Metrics.statusRowHeight, maxLines: statusLineLimit
            )

        let linksWidth = links.reduce(CGFloat(0)) { $0 + $1.width } + Self.linkGaps(links)
        let firstRowWidth = rowWidth - (links.isEmpty ? 0 : linksWidth + Theme.Space.sm)
        var rows: [[ChipPlacement]] = []
        var row: [ChipPlacement] = []
        var x: CGFloat = 0
        for chip in (showsColumns ? workspace.columns : []).map(SidebarColumnChip.init) {
            let available = rows.isEmpty ? firstRowWidth : rowWidth
            // A first chip too wide for the space left of the links starts
            // on the next line, never under them.
            if x + chip.width > available, !row.isEmpty || (rows.isEmpty && available < rowWidth) {
                rows.append(row)
                row = []
                x = 0
            }
            row.append(ChipPlacement(chip: chip, x: x))
            x += chip.width + Metrics.chipGap
        }
        if !row.isEmpty { rows.append(row) }
        chipRows = rows

        // The block is as wide as the card's content; its lines of text
        // start under the title.
        let blockHeight = (block?.height ?? 0) + Metrics.actionBlockHeight(
            actions, width: rowWidth + textX - Metrics.workspaceInsetX - Metrics.cardPaddingX, textWidth: rowWidth
        )
        if isCompact {
            self.height = Metrics.compactRowHeight
        } else if workspace.isLead {
            // A block ends a row's padding above its edge, as on a task row.
            self.height = leadRowHeight + (blocked ? Metrics.statusRowHeight : 0) + blockHeight + (actions.isEmpty ? 0 : Metrics.rowPaddingY)
        } else if isClosed {
            self.height = Metrics.glassLineHeight
        } else {
            var height = paddingY * 2 + Metrics.titleRowHeight + titleGap
                + CGFloat(statusLineCount + agentLines.reduce(0) { $0 + $1.lineCount } + (goal == nil ? 0 : 1) + (statusBelowStep ? 1 : 0))
                * Metrics.statusRowHeight
            if planStepLines > 0 { height += Metrics.columnsGap + CGFloat(planStepLines) * SidebarPlanRowRenderer.stepHeight }
            let lineCount = CGFloat(max(rows.count, links.isEmpty ? 0 : 1))
            if lineCount > 0 {
                height += Metrics.columnsGap + lineCount * Metrics.chipHeight + (lineCount - 1) * Metrics.chipGap
            }
            self.height = height + blockHeight
        }
    }

    /// A kept agent's line with nothing to read or press: not selected, asking nothing, offering nothing, and its
    /// wake, if it has one, still ahead.
    static func isQuiet(_ workspace: WorkspaceInfo, summary: SidebarRowSummary) -> Bool {
        !workspace.isActive && workspace.cardActions.isEmpty && summary.status.action == nil
            && [.idle, .finished, .working].contains(summary.mark) && workspace.talk == nil
            && (!summary.saysWake || workspace.wake?.state == .next)
    }

    /// Where the row's text starts: past its state mark, or its character.
    let textX: CGFloat
    /// Above the title's line and under the row's last one: a glass line's name sits in the middle of its height.
    let paddingY: CGFloat
    let titleGap: CGFloat
    let leadRowHeight: CGFloat
    /// A Mission child's row sits further right, under its parent's.
    let nestIndent: CGFloat
    var cardX: CGFloat { Metrics.workspaceInsetX + nestIndent }
    var cardWidth: CGFloat { sidebarWidth - Metrics.workspaceInsetX * 2 - nestIndent }
    var contentX: CGFloat { cardX + Metrics.cardPaddingX }
    var contentMaxX: CGFloat { cardX + cardWidth - Metrics.cardPaddingX }
    /// Titles, status lines and chips start here, past the state mark.
    var indentX: CGFloat { textX + nestIndent }

    /// Between the feedback and the pull request, and the pull request and
    /// its checks.
    static func linkGaps(_ links: [SidebarCardLink]) -> CGFloat {
        CGFloat(max(links.count - 1, 0)) * Theme.Space.xs
    }

    /// The selected row's links: its changes (the diff opens in the
    /// editor), then its pull request's feedback, number and checks.
    private static func links(for workspace: WorkspaceInfo) -> [SidebarCardLink] {
        var links: [SidebarCardLink] = []
        if let stats = workspace.diffStats {
            links.append(SidebarCardLink(
                text: SidebarRenderer.diffAttributedString(stats),
                url: SidebarView.diffActionURL(workspaceIndex: workspace.index),
                toolTip: "\(SidebarRenderer.formatDiffStats(stats)) — show the diff"
            ))
        }
        guard let pullRequest = workspace.prInfo else { return links }
        if let feedback = workspace.prFeedback {
            links.append(SidebarCardLink(
                text: feedbackText(feedback),
                url: SidebarView.prFeedbackActionURL(workspaceID: workspace.id),
                toolTip: "PR feedback nobody dealt with: \(feedback.humans) from people, \(feedback.bots) from bots"
            ))
        }
        let (_, color) = SidebarRenderer.prStateDisplay(pullRequest)
        let font = Theme.Font.mono
        let number = NSMutableAttributedString()
        let symbol = pullRequest.state == .merged ? Theme.Symbol.merged : Theme.Symbol.pullRequest
        if let icon = SidebarRenderer.symbol(symbol, color: color) {
            number.append(SidebarColumnChip.attachment(icon, side: 12, font: font))
            number.append(SidebarColumnChip.spacer())
        }
        number.append(NSAttributedString(string: "#\(pullRequest.number)", attributes: [
            .font: font, .foregroundColor: color
        ]))
        links.append(SidebarCardLink(
            text: number,
            url: SidebarView.openActionURL(workspaceIndex: workspace.index, url: pullRequest.url),
            toolTip: SidebarRenderer.pullRequestToolTip(pullRequest)
        ))
        if let ciStatus = pullRequest.ciStatus, pullRequest.state == .open {
            let display = SidebarRenderer.ciStatusDisplay(ciStatus)
            if let name = display.symbol, let icon = SidebarRenderer.symbol(name, color: display.color) {
                // The failed check, else the PR's Checks tab, which lists
                // running and finished runs.
                let url = (ciStatus == "FAILURE" ? pullRequest.failedCheckUrl : nil) ?? "\(pullRequest.url)/checks"
                links.append(SidebarCardLink(
                    text: SidebarColumnChip.attachment(icon, side: 12, font: font),
                    url: SidebarView.openActionURL(workspaceIndex: workspace.index, url: url),
                    toolTip: "Checks \(display.text)"
                ))
            }
        }
        return links
    }

    private static func feedbackText(_ feedback: PRFeedback.Counts) -> NSAttributedString {
        let font = Theme.Font.caption
        let text = NSMutableAttributedString()
        for (symbol, count) in [(Theme.Symbol.prFeedback, feedback.humans), (Theme.Symbol.botFeedback, feedback.bots)] where count > 0 {
            if text.length > 0 { text.append(SidebarColumnChip.spacer(6)) }
            if let icon = SidebarRenderer.symbol(symbol, color: Theme.SidebarColor.textSecondary) {
                text.append(SidebarColumnChip.attachment(icon, side: 12, font: font))
                text.append(SidebarColumnChip.spacer(2))
            }
            text.append(NSAttributedString(string: "\(count)", attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.textSecondary
            ]))
        }
        return text
    }
}
