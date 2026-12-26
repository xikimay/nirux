import AppKit

/// A column's chip on the open row: its icon, then what it is doing.
/// Clicking it focuses the column; a restored agent's chip is its Resume
/// button.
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
                .font: font, .foregroundColor: attention == .finished ? Theme.SidebarColor.textOnPane : color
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
        case .plain: return Theme.SidebarColor.textOnPane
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

/// A link of the open row's; with no `url`, words with a tooltip.
@MainActor
struct SidebarCardLink {
    let text: NSAttributedString
    let width: CGFloat
    let url: String?
    let toolTip: String

    init(text: NSAttributedString, url: String?, toolTip: String) {
        self.text = text
        width = ceil(text.size().width)
        self.url = url
        self.toolTip = toolTip
    }

    /// On the amber, a green or a red is hard to read.
    func inOneColour(_ color: NSColor) -> Self {
        let text = NSMutableAttributedString(attributedString: text)
        text.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: text.length))
        return Self(text: text, url: url, toolTip: toolTip)
    }
}

/// What a row shows, and how tall it is: its title and the time, one
/// sentence, what the user is asked, then the open row's details. Its
/// height is the sum of what `SidebarWorkspaceCardRenderer` draws.
@MainActor
struct SidebarCardLayout {
    typealias Metrics = SidebarExpandedMetrics

    /// Words as the row prints them: whole, or cut after a whole word past
    /// `limit` lines.
    struct Lines {
        let text: NSAttributedString
        let whole: String
        let lineHeight: CGFloat
        let count: Int
        var isCut: Bool { text.string != whole }
        var height: CGFloat { CGFloat(count) * lineHeight }

        @MainActor init(_ whole: NSAttributedString, lineHeight: CGFloat, limit: Int, width: CGFloat) {
            text = SidebarWrappedText.cutAtWord(whole, width: width, lineHeight: lineHeight, maxLines: limit) ?? whole
            self.whole = whole.string
            self.lineHeight = lineHeight
            count = SidebarWrappedText.lineCount(text, width: width, lineHeight: lineHeight, maxLines: limit)
        }
    }

    /// The title line's right end: the time, or what a glass line does.
    struct End {
        let text: NSAttributedString
        let toolTip: String?
        let spoken: String?
    }

    struct Piece {
        enum Content {
            case sentence(Lines)
            case words(Lines)
            case action(SidebarCardAction)
            case steps
            /// The columns' chips, and links at the line's end, or at its start with no chip.
            case strip([SidebarColumnChip], [SidebarCardLink])
        }

        let content: Content
        /// Above it.
        let gap: CGFloat
        let height: CGFloat
    }

    let workspace: WorkspaceInfo
    let sidebarWidth: CGFloat
    /// An archived row that asks nothing: one line.
    let isCompact: Bool
    let summary: SidebarRowSummary
    let mark: SidebarRowMark
    /// The Lead's or a kept agent's glass character, where its line is one of the agents' pane.
    let figure: GlassFigure?
    let characterState: CharacterState
    let title: Lines
    let end: End?
    let pieces: [Piece]
    /// Its last wake's turn is over and its row wasn't opened since: a dot after its name.
    let showsNewDot: Bool
    /// Above the title and under the last line.
    let paddingY: CGFloat
    let height: CGFloat

    init(workspace: WorkspaceInfo, sidebarWidth: CGFloat, now: Date) {
        self.workspace = workspace
        self.sidebarWidth = sidebarWidth
        let summary = workspace.rowSummary(now: now)
        self.summary = summary
        isCompact = workspace.showsCompactRow
        mark = !isCompact ? summary.mark : workspace.cardState == .done ? .merged : .idle
        figure = isCompact ? nil : workspace.figure
        characterState = workspace.characterState(summary: summary)
        showsNewDot = workspace.last?.isNew == true && !workspace.isActive
        let textX = (figure == nil ? Metrics.textX : Metrics.glassTextX) + Metrics.nestIndent * CGFloat(workspace.nestDepth)
        self.textX = textX
        let width = max(1, sidebarWidth - Metrics.workspaceInsetX - Metrics.cardPaddingX - textX)
        // A ground of its own is lighter: so are its greys.
        let ink = workspace.isActive || summary.mark == .needsYou ? Theme.SidebarColor.textOnPane : Theme.SidebarColor.textSecondary
        pieces = isCompact ? [] : Self.pieces(workspace, summary: summary, isGlass: figure != nil, width: width, ink: ink, now: now)
        end = figure == nil ? Self.timeEnd(workspace, summary: summary, isCompact: isCompact, ink: ink)
            : Self.glassEnd(workspace, state: characterState, saysWork: Self.isQuiet(workspace, summary: summary))
        let isAtRest = pieces.isEmpty && !workspace.isActive && figure == nil
        let (font, color) = isCompact ? (Theme.Font.body, Theme.SidebarColor.textSecondary)
            : isAtRest ? (Theme.Font.titleAtRest, Theme.SidebarColor.textSecondary) : (Theme.Font.title, Theme.Color.textPrimary)
        let endWidth = max(Metrics.menuButtonWidth, end.map { Self.width(of: $0) } ?? 0)
        title = Lines(
            NSAttributedString(string: workspace.title, attributes: [.font: font, .foregroundColor: color]),
            lineHeight: Metrics.titleRowHeight, limit: workspace.isActive && !isCompact ? Metrics.openTitleMaxLines : 1,
            width: max(1, width - endWidth - Theme.Space.sm)
        )
        let oneLine = figure == nil ? Metrics.compactRowHeight : Metrics.glassLineHeight
        paddingY = isCompact || isAtRest || figure != nil ? (oneLine - Metrics.titleRowHeight) / 2 : Metrics.rowPaddingY
        height = paddingY * 2 + title.height + pieces.reduce(0) { $0 + $1.gap + $1.height }
    }

    var isAsking: Bool { !isCompact && mark == .needsYou }
    /// As the row prints it; nil where its title says it all.
    var sentence: Lines? {
        pieces.lazy.compactMap { if case .sentence(let lines) = $0.content { lines } else { nil } }.first
    }
    /// Where the row's text starts: past its state mark, or its character.
    let textX: CGFloat
    /// A Mission child's row sits further right, under its parent's.
    var nestIndent: CGFloat { Metrics.nestIndent * CGFloat(workspace.nestDepth) }
    var cardX: CGFloat { Metrics.workspaceInsetX + nestIndent }
    var cardWidth: CGFloat { sidebarWidth - Metrics.workspaceInsetX * 2 - nestIndent }
    var maxX: CGFloat { cardX + cardWidth - Metrics.cardPaddingX }
    var textWidth: CGFloat { max(1, maxX - textX) }

    // MARK: - Under the title

    private static func pieces(
        _ workspace: WorkspaceInfo, summary: SidebarRowSummary, isGlass: Bool, width: CGFloat, ink: NSColor, now: Date
    ) -> [Piece] {
        var pieces: [Piece] = []
        func add(_ content: Piece.Content, gap: CGFloat = Metrics.pieceGap, height: CGFloat) {
            pieces.append(Piece(content: content, gap: gap, height: height))
        }
        func add(_ words: String, font: NSFont = Theme.Font.body, color: NSColor, lineHeight: CGFloat = Metrics.sentenceLineHeight, limit: Int) {
            let lines = Lines(
                NSAttributedString(string: words, attributes: [.font: font, .foregroundColor: color]),
                lineHeight: lineHeight, limit: limit, width: width
            )
            add(.words(lines), height: lines.height)
        }
        func addCaption(_ words: String, font: NSFont = Theme.Font.caption, limit: Int = 1) {
            add(words, font: font, color: ink, lineHeight: Metrics.actionLineHeight, limit: limit)
        }
        let isOpen = workspace.isActive
        if printsSentence(workspace, summary: summary, isGlass: isGlass) {
            let lines = Lines(
                sentence(summary, ink: ink), lineHeight: Metrics.sentenceLineHeight, limit: summary.lineLimit(isOpen: isOpen), width: width
            )
            add(.sentence(lines), gap: Metrics.sentenceGap, height: lines.height)
        }
        let actions = workspace.cardActions(summary)
        for action in actions where !action.isDetail {
            // The sentence names who asks first; another one is named here.
            if case let .approval(_, agent, approval) = action {
                let asker = "\(agent) \(RequestChoices.permissionVerb(toolName: approval.toolName))"
                if !summary.sentence.hasSuffix(asker) { addCaption(asker) }
            }
            add(.action(action), height: Metrics.height(of: action, width: width))
        }
        let isDetailed = isOpen && !workspace.isLead
        if isDetailed {
            if summary.overBlock == nil, let goal = WorkspaceInfo.oneRunOfWords(workspace.purpose) { add(goal, color: ink, limit: 2) }
            if summary.isAtRest, let standing = workspace.statusLine { add(standing, color: ink, limit: 2) }
            if let last = workspace.last { add(last.line, color: last.words == nil ? ink : Theme.Color.textPrimary, limit: 2) }
            if let watch = workspace.watch { add(watch, color: ink, limit: 2) }
        }
        for (chips, links) in strips(workspace, isAsking: summary.mark == .needsYou, width: width, now: now) {
            add(.strip(chips, links), height: chips.isEmpty ? Metrics.sentenceLineHeight : Metrics.chipHeight)
        }
        if isDetailed, !workspace.planSteps.isEmpty {
            add(.steps, height: SidebarPlanRowRenderer.stepsHeight(workspace.planSteps))
        }
        if isDetailed, let round = workspace.followUp?.roundText { addCaption(round) }
        for action in actions where action.isDetail { add(.action(action), height: Metrics.height(of: action, width: width)) }
        if isDetailed, let branch = workspace.gitBranch { addCaption(branch, font: Metrics.monoFont) }
        return pieces
    }

    /// Not where the title says it all, nor on a glass line that says it at its right end.
    private static func printsSentence(_ workspace: WorkspaceInfo, summary: SidebarRowSummary, isGlass: Bool) -> Bool {
        if summary.isAtRest || (isGlass && isQuiet(workspace, summary: summary)) { return false }
        return !workspace.isLead || [.needsYou, .error, .asking, .blocked, .working].contains(summary.mark)
    }

    /// One colour at most: amber, the user is waited for; red, it broke.
    private static func sentence(_ summary: SidebarRowSummary, ink: NSColor) -> NSAttributedString {
        let status = summary.status
        let color: NSColor? = switch status.tone {
        case .needsYou: Theme.SidebarColor.waiting
        case .error: Theme.SidebarColor.error
        case .neutral, .branch: nil
        }
        let text = NSMutableAttributedString(string: summary.sentence, attributes: [
            .font: color == nil ? Theme.Font.body : Theme.Font.bodyMedium, .foregroundColor: color ?? ink
        ])
        for (end, color) in [(status.greyEnd, ink), (status.linkText, Theme.SidebarColor.accent)] {
            guard let end, summary.sentence.hasSuffix(end) else { continue }
            let range = NSRange(location: text.length - (end as NSString).length, length: (end as NSString).length)
            text.addAttributes([.font: Theme.Font.body, .foregroundColor: color], range: range)
        }
        return text
    }

    /// A kept agent's line, or the Lead's, with nothing to read or press:
    /// asking nothing, offering nothing, and its wake, if it has one, still
    /// ahead. An agent's open line always says its sentence.
    static func isQuiet(_ workspace: WorkspaceInfo, summary: SidebarRowSummary) -> Bool {
        (workspace.isLead || !workspace.isActive) && workspace.cardActions(summary).allSatisfy(\.isDetail) && summary.status.action == nil
            && [.idle, .finished, .working].contains(summary.mark) && workspace.talk == nil
            && (!summary.saysWake || workspace.wake?.state == .next)
    }

    /// The open row's columns, when there are several, with the links beside them if one line holds both. The
    /// Lead's has its session's pull requests alone; so has a closed row when one of them, for no product task, has
    /// trouble: nothing else says it.
    private static func strips(
        _ workspace: WorkspaceInfo, isAsking: Bool, width: CGFloat, now: Date
    ) -> [([SidebarColumnChip], [SidebarCardLink])] {
        let isDetailed = workspace.isActive && !workspace.isLead
        let shownLinks = isDetailed ? links(for: workspace, now: now)
            : workspace.isActive || workspace.pullSummary?.otherIssue != nil ? [tasksLink(workspace)].compactMap(\.self) : []
        // One column is what the row says, unless only its chip resumes it.
        let showsChips = isDetailed && (workspace.columns.count > 1 || workspace.columns.contains { $0.deferredAgent?.goesOn == true })
        let chips = lines(
            showsChips ? workspace.columns.map(SidebarColumnChip.init) : [],
            gap: Metrics.chipGap, width: width, \.width
        )
        let links = lines(
            shownLinks.map { isAsking ? $0.inOneColour(Theme.SidebarColor.textOnPane) : $0 }, gap: Metrics.linkGap, width: width, \.width
        )
        if let last = chips.last, let first = links.first, links.count == 1,
           Self.width(of: last, gap: Metrics.chipGap, \.width) + Theme.Space.sm + Self.width(of: first, gap: Metrics.linkGap, \.width) <= width {
            return chips.dropLast().map { ($0, []) } + [(last, first)]
        }
        return chips.map { ($0, []) } + links.map { ([], $0) }
    }

    /// `items` in order, on as few lines as `width` holds.
    private static func lines<Item>(_ items: [Item], gap: CGFloat, width: CGFloat, _ itemWidth: (Item) -> CGFloat) -> [[Item]] {
        items.reduce(into: [[Item]]()) { lines, item in
            if let last = lines.last, Self.width(of: last + [item], gap: gap, itemWidth) <= width {
                lines[lines.count - 1].append(item)
            } else {
                lines.append([item])
            }
        }
    }

    static func width<Item>(of line: [Item], gap: CGFloat, _ itemWidth: (Item) -> CGFloat) -> CGFloat {
        line.reduce(0) { $0 + itemWidth($1) } + gap * CGFloat(max(line.count - 1, 0))
    }

    // MARK: - The title line's right end

    static func width(of end: End) -> CGFloat { ceil(end.text.size().width) + 2 * Metrics.labelInset }

    /// How long the turn has run, how long the task has waited or sat; an archived task's merged pull request.
    private static func timeEnd(_ workspace: WorkspaceInfo, summary: SidebarRowSummary, isCompact: Bool, ink: NSColor) -> End? {
        let color = ink == Theme.SidebarColor.textOnPane ? ink : Theme.SidebarColor.textTertiary
        func end(_ words: String, _ toolTip: String) -> End {
            End(text: NSAttributedString(string: words, attributes: [.font: Metrics.digitsFont, .foregroundColor: color]),
                toolTip: toolTip, spoken: toolTip)
        }
        if isCompact, workspace.cardState == .done, let pullRequest = workspace.prInfo {
            return end("#\(pullRequest.number)", SidebarRenderer.pullRequestToolTip(pullRequest))
        }
        guard !workspace.isLead else { return nil }
        return switch summary.trailing {
        case .turn(let text)?: end(text, "This turn has run \(text)")
        case .age("now")?: end("now", "Last activity less than a minute ago")
        case .age(let text)?: end(text, "Last activity \(text) ago")
        case nil: nil
        }
    }

    /// Asleep, a moon and the day it wakes; working, that it does, where nothing under its name says it.
    private static func glassEnd(_ workspace: WorkspaceInfo, state: CharacterState, saysWork: Bool) -> End? {
        let font = Metrics.digitsFont
        switch state {
        case .asleep:
            guard let wake = workspace.wake, let when = wake.when else { return nil }
            let text = NSMutableAttributedString()
            if let moon = SidebarRenderer.symbol(Theme.Symbol.asleep, color: Theme.SidebarColor.textSecondary) {
                text.append(SidebarColumnChip.attachment(moon, side: 9, font: font))
                text.append(SidebarColumnChip.spacer(font: font))
            }
            text.append(NSAttributedString(string: when, attributes: [.font: font, .foregroundColor: Theme.SidebarColor.textSecondary]))
            return End(text: text, toolTip: wake.line, spoken: "asleep until \(when)")
        case .working where saysWork:
            let text = NSAttributedString(string: "Working", attributes: [.font: font, .foregroundColor: Theme.SidebarColor.success])
            return End(text: text, toolTip: nil, spoken: "working")
        default:
            return nil
        }
    }

    // MARK: - The open row's links

    /// Its changes (the diff opens in the editor), its pull request's
    /// feedback, number and checks, its product tasks, its reviews.
    private static func links(for workspace: WorkspaceInfo, now: Date) -> [SidebarCardLink] {
        var links: [SidebarCardLink] = []
        if let stats = workspace.diffStats {
            links.append(SidebarCardLink(
                text: SidebarRenderer.diffAttributedString(stats),
                url: SidebarView.diffActionURL(workspaceIndex: workspace.index),
                toolTip: "\(SidebarRenderer.formatDiffStats(stats)) — show the diff"
            ))
        }
        if let pullRequest = workspace.prInfo { links += pullRequestLinks(pullRequest, of: workspace) }
        if let tasks = tasksLink(workspace) { links.append(tasks) }
        if let reviews = workspace.reviewBadges {
            links.append(SidebarCardLink(
                text: SidebarReviewBadgesRow.text(reviews), url: nil, toolTip: SidebarReviewBadgesRow.toolTip(reviews, now: now)
            ))
        }
        return links
    }

    private static func pullRequestLinks(_ pullRequest: PRInfo, of workspace: WorkspaceInfo) -> [SidebarCardLink] {
        var links: [SidebarCardLink] = []
        if let feedback = workspace.prFeedback {
            links.append(SidebarCardLink(
                text: feedbackText(feedback),
                url: SidebarView.prFeedbackActionURL(workspaceID: workspace.id),
                toolTip: "PR feedback nobody dealt with: \(feedback.humans) from people, \(feedback.bots) from bots"
            ))
        }
        let (_, color) = SidebarRenderer.prStateDisplay(pullRequest)
        let font = Metrics.monoFont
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

    /// The product tasks its session is for, else how many pull requests it
    /// has: the session's list of them. The Product row says a task's
    /// trouble; a pull request of no task has it said here, in their place.
    private static func tasksLink(_ workspace: WorkspaceInfo) -> SidebarCardLink? {
        guard let summary = workspace.pullSummary else { return nil }
        let label = summary.references.first.map { $0 + (summary.references.count > 1 ? " +\(summary.references.count - 1)" : "") } ?? summary.countText
        let text = (summary.otherIssue.map { "Other PR · " + $0.label } ?? label) + " ›"
        return SidebarCardLink(
            text: NSAttributedString(string: text, attributes: [
                .font: Theme.Font.caption,
                .foregroundColor: summary.otherIssue == nil ? Theme.SidebarColor.textOnPane : Theme.SidebarColor.error
            ]),
            url: SidebarView.sessionPullsPrefix + workspace.id, toolTip: "Session Pull Requests, " + summary.detail
        )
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