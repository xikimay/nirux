import AppKit

/// What happened while the user was away (Settings › Notifications): the
/// space's tasks whose last turn ended meanwhile, on a card above the task
/// list. Activating Nirux clears the rows' "finished" marks; this keeps the
/// list until the user has opened each task or dismissed it.
struct SidebarCatchUp: Hashable {
    /// What a listed task is now, in the order the card lists them.
    enum Kind: Int, Hashable, Comparable {
        /// Waits on the user (amber).
        case asks
        /// Broke (red).
        case broken
        /// Its turn is over: its status line, by a grey check.
        case done
        /// Blocked, asking its parent or waiting for its checks: its row's line, by a grey dot.
        case quiet
        /// At work again (green).
        case working

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Row: Hashable {
        let workspaceID: String
        let title: String
        let kind: Kind
        let text: String
        /// The icon by the row (`icon(for:row:)`): only what it shows, so
        /// the card changes, and its presses wait again, only when the user
        /// can see it change.
        let icon: StateIcon

        /// `icon` nil: its kind's.
        init(workspaceID: String, title: String, kind: Kind, text: String, icon: StateIcon? = nil) {
            self.workspaceID = workspaceID
            self.title = title
            self.kind = kind
            self.text = text
            self.icon = icon ?? SidebarCatchUp.icon(for: kind, row: nil)
        }
    }

    /// The icon a row of `kind` shows: its task row's (`row`) while it asks
    /// or is blocked, a grey check once its turn is over.
    static func icon(for kind: Kind, row: StateIcon?) -> StateIcon {
        switch kind {
        case .done: StateIcon(.finished)
        case .asks: row.flatMap { $0.waitsForUser ? $0 : nil } ?? StateIcon(.needsYou(.question))
        case .broken: StateIcon(.error)
        case .quiet: row ?? StateIcon(.idle)
        case .working: StateIcon(.working, stage: row?.stage ?? 0)
        }
    }

    /// Tasks of another space the list holds: shown there.
    struct OtherSpace: Hashable {
        let profileID: String
        let name: String
        let count: Int
    }

    /// When the absence it lists began ("since 12:40").
    let since: String
    /// Needs-you first, then broken, then done; the latest turn end first
    /// within each.
    let rows: [Row]
    let otherSpaces: [OtherSpace]
    var isExpanded = false

    var count: Int { rows.count + otherSpaces.reduce(0) { $0 + $1.count } }

    /// A listed task as its row says it: what it asks, what broke, that it
    /// works again, is blocked or asks its parent; else, its turn over (the
    /// pull request's line aside), its last turn's line.
    @MainActor
    static func row(for info: WorkspaceInfo) -> Row {
        let summary = info.rowSummary
        let kind: Kind = switch summary.mark {
        case .needsYou: .asks
        case .error: .broken
        case .working: .working
        case .blocked, .asking: .quiet
        case .checksRunning where info.awaitedChecks != nil: .quiet
        case .idle, .finished, .readyToMerge, .merged, .checksRunning: .done
        }
        let text = kind == .done ? info.turnStatusLine ?? "Done" : summary.statusAlone
        return Row(
            workspaceID: info.id, title: info.title, kind: kind, text: text,
            icon: icon(for: kind, row: info.stateIcon(summary: summary))
        )
    }

    /// "since 12:40", in the user's clock format: it doesn't age on screen
    /// as "42m" would.
    static func sinceText(_ time: TimeInterval) -> String {
        "since " + DateFormatter.localizedString(from: Date(timeIntervalSince1970: time), dateStyle: .none, timeStyle: .short)
    }

    var accessibilityLabel: String {
        "While you were away, \(since): \(count == 1 ? "1 task" : "\(count) tasks")"
    }
}

/// What a click on the card does.
enum SidebarCatchUpAction: Hashable {
    case dismiss
    case toggle
    case open(workspaceID: String)
    case space(profileID: String)
}

/// The catch-up card's views and hit areas, in the sidebar's coordinates:
/// in the flow above the task list, never over a row.
@MainActor
struct SidebarCatchUpCardRenderer {
    enum Metrics {
        static let paddingTop: CGFloat = 7
        static let paddingBottom: CGFloat = 6
        static let headerHeight: CGFloat = 18
        static let rowHeight: CGFloat = 34
        static let lineHeight: CGFloat = 18
        static let dismissSize: CGFloat = 16
        /// Between the card and the first task row.
        static let gapBelow: CGFloat = 6
    }

    let catchUp: SidebarCatchUp
    let sidebarWidth: CGFloat
    /// The card's top edge.
    let top: CGFloat
    /// VoiceOver presses a row or a button.
    let press: (SidebarCatchUpAction) -> Void

    static func height(of catchUp: SidebarCatchUp) -> CGFloat {
        let detail = CGFloat(catchUp.rows.count) * Metrics.rowHeight + CGFloat(catchUp.otherSpaces.count) * Metrics.lineHeight
        return Metrics.paddingTop + Metrics.headerHeight + (catchUp.isExpanded ? detail : 0) + Metrics.paddingBottom
    }

    func render() -> (views: [NSView], hitAreas: [SidebarHitArea]) {
        typealias Row = SidebarExpandedMetrics
        var views: [NSView] = []
        var hitAreas: [SidebarHitArea] = []
        let height = Self.height(of: catchUp)
        let card = NSRect(x: Row.workspaceInsetX, y: top - height, width: sidebarWidth - 2 * Row.workspaceInsetX, height: height)
        let background = SidebarBackgroundView(frame: card)
        background.wantsLayer = true
        background.layer?.cornerRadius = Theme.Radius.card
        background.layer?.backgroundColor = Theme.Color.fillHover.cgColor
        background.setAccessibilityElement(true)
        background.setAccessibilityRole(.group)
        background.setAccessibilityLabel(catchUp.accessibilityLabel)
        views.append(background)

        let textX = Row.textX
        let textWidth = card.maxX - Row.cardPaddingX - textX
        var y = card.maxY - Metrics.paddingTop - Metrics.headerHeight
        let arrow = catchUp.isExpanded ? "⌄" : "›"
        let header = label("While you were away · \(catchUp.count)  \(arrow)", font: Theme.Font.captionEmphasized, color: Theme.Color.textPrimary)
        let toggleFrame = NSRect(x: card.minX, y: y, width: card.width - Metrics.dismissSize - Theme.Space.md, height: Metrics.headerHeight)
        header.frame = toggleFrame.insetBy(dx: Row.cardPaddingX, dy: 0)
        views.append(header)
        let verb = catchUp.isExpanded ? "Hide" : "Show"
        let toggle = pressable(frame: toggleFrame, label: "\(verb) details, \(catchUp.accessibilityLabel)", action: .toggle)
        toggle.toolTip = catchUp.accessibilityLabel
        views.append(toggle)
        hitAreas.append(SidebarHitArea(frame: toggleFrame, region: .catchUp(.toggle)))
        let dismissFrame = NSRect(
            x: card.maxX - Theme.Space.xs - Metrics.dismissSize, y: y + (Metrics.headerHeight - Metrics.dismissSize) / 2,
            width: Metrics.dismissSize, height: Metrics.dismissSize
        )
        let dismiss = SidebarBadgeView(text: "", textColor: Theme.SidebarColor.textTertiary, fillColor: .clear, font: Theme.Font.caption)
        dismiss.symbolName = Theme.Symbol.dismiss
        dismiss.frame = dismissFrame
        dismiss.toolTip = "Dismiss"
        dismiss.setAccessibilityElement(true)
        dismiss.setAccessibilityRole(.button)
        dismiss.setAccessibilityLabel("Dismiss what happened while you were away")
        dismiss.onPress = {
            press(.dismiss)
            return true
        }
        views.append(dismiss)
        hitAreas.append(SidebarHitArea(frame: dismissFrame.insetBy(dx: -3, dy: -1), region: .catchUp(.dismiss)))

        guard catchUp.isExpanded else { return (views, hitAreas) }
        for row in catchUp.rows {
            y -= Metrics.rowHeight
            let frame = NSRect(x: card.minX, y: y, width: card.width, height: Metrics.rowHeight)
            views.append(SidebarWorkspaceCardRenderer.stateIconView(
                row.icon, size: SidebarExpandedMetrics.stateIconSize,
                center: NSPoint(x: SidebarExpandedMetrics.markCenterX, y: y + Metrics.rowHeight - 10)
            ))
            let title = label(row.title, font: Theme.Font.body, color: Theme.Color.textPrimary)
            title.frame = NSRect(x: textX, y: y + 16, width: textWidth, height: 16)
            views.append(title)
            let line = label(row.text, font: Theme.Font.caption, color: color(of: row.kind))
            line.frame = NSRect(x: textX, y: y + 2, width: textWidth, height: 14)
            views.append(line)
            let action = SidebarCatchUpAction.open(workspaceID: row.workspaceID)
            // On top of the labels: the whole line, when the row cuts it.
            let button = pressable(frame: frame, label: "\(row.title): \(row.text)", action: action)
            button.toolTip = "\(row.title)\n\(row.text)"
            views.append(button)
            hitAreas.append(SidebarHitArea(frame: frame, region: .catchUp(action)))
        }
        for space in catchUp.otherSpaces {
            let text = "Also in \(space.name) · \(space.count)"
            let action = SidebarCatchUpAction.space(profileID: space.profileID)
            y -= Metrics.lineHeight
            let frame = NSRect(x: card.minX, y: y, width: card.width, height: Metrics.lineHeight)
            let link = label(text, font: Theme.Font.caption, color: Theme.SidebarColor.accent)
            link.frame = NSRect(x: textX, y: y + 2, width: textWidth, height: 14)
            views.append(link)
            views.append(pressable(frame: frame, label: text, action: action))
            hitAreas.append(SidebarHitArea(frame: frame, region: .catchUp(action)))
        }
        return (views, hitAreas)
    }

    private func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField.sidebarLine(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        label.setAccessibilityElement(false)
        return label
    }

    private func color(of kind: SidebarCatchUp.Kind) -> NSColor {
        switch kind {
        case .asks: Theme.SidebarColor.waiting
        case .broken: Theme.SidebarColor.error
        case .done, .quiet, .working: Theme.SidebarColor.textSecondary
        }
    }

    private func pressable(frame: NSRect, label: String, action: SidebarCatchUpAction) -> NSView {
        let view = SidebarSectionToggleView(frame: frame)
        view.takesKeyboard = true
        view.focusRingType = .exterior
        view.setAccessibilityLabel(label)
        view.onPress = { [press] in press(action) }
        return view
    }
}
