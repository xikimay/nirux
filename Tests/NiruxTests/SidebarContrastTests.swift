import AppKit
import XCTest
@testable import Nirux

/// The sidebar's words against what lies under them, read from its pixels (WCAG's ratio: 4.5 for small text).
@MainActor
final class SidebarContrastTests: XCTestCase {
    private enum Desktop: CaseIterable {
        case black, white

        /// `MainWindowContent`'s frost over it, read off a screen on macOS 27.3.
        var frost: NSColor { NSColor(hex: self == .black ? 0x262626 : 0x565656) }
    }

    private struct Reading {
        let words: String
        let ink: NSColor
        let ground: NSColor
        let ratio: CGFloat
    }

    func testEveryWordReadsOverABlackAndAWhiteDesktop() throws {
        let rows = self.rows(selected: "")
        let sidebar = self.sidebar()
        for (row, next) in zip(rows, rows.dropFirst() + rows.prefix(1)) {
            show(self.rows(selected: row.title), in: sidebar)
            func check(_ level: InterfaceTransparency, _ desktop: Desktop, pointer: SidebarHoverTarget? = nil) throws {
                sidebar.show(level: level, resolveLevel: { $0 })
                sidebar.setHoverTarget(pointer)
                let readings = try autoreleasepool { try self.readings(of: sidebar, over: window(level, over: desktop.frost)) }
                XCTAssertGreaterThan(Set(readings.map(\.ground)).count, 5, "the panes drew")
                for reading in readings where reading.ratio < 4.5 {
                    XCTFail("\(reading), \(level), \(desktop) desktop, \(row.title) open, pointer: \(pointer.map { "\($0)" } ?? "none")")
                }
            }
            // The words are light: over white, every level alike, is where they can fail.
            try check(.glass, .white, pointer: .workspaceCard(next.index))
            for column in row.columns {
                try check(.glass, .white, pointer: .columnRow(workspaceIndex: row.index, columnIndex: column.index))
            }
            guard row.isLead else { continue }
            for level in InterfaceTransparency.allCases {
                for desktop in Desktop.allCases { try check(level, desktop) }
            }
        }
    }

    /// Icons and strokes, which need 3, on the lightest lines: an open agent's, and one that also waits for the user.
    func testEveryMarkShowsOnTheLightestLine() {
        let icons = [StateIcon(.idle), StateIcon(.working), StateIcon(.needsYou(.question)), StateIcon(.error), StateIcon(.merged)]
        let rings = [CharacterState.working, .asking, .failed].compactMap(\.ringColour)
        let marks = icons.map(\.sidebarColor) + rings + [Theme.SidebarColor.textTertiary]
        for level in InterfaceTransparency.allCases {
            for desktop in Desktop.allCases {
                let pane = [SidebarView.background(drawn: level, railShown: false), Theme.Color.agentsPane]
                for grounds in [[Theme.Color.selectionGlass], [Theme.Color.waitingGlass, Theme.Color.selectionGlassOnAmber]] {
                    let line = (pane + grounds).reduce(window(level, over: desktop.frost)) { Theme.Color.tint($1, $1.alphaComponent, over: $0) }
                    for mark in marks {
                        XCTAssertGreaterThanOrEqual(ratio(mark, on: line), 3, "\(mark), \(level), \(desktop) desktop, \(grounds.count) grounds")
                    }
                }
            }
        }
    }

    private func window(_ level: InterfaceTransparency, over frost: NSColor) -> NSColor {
        Theme.Color.tint(Theme.Color.canvas, GlassView.tintAlpha(for: level, role: .chrome), over: frost)
    }

    // MARK: - Pixels

    private func readings(of sidebar: SidebarView, over window: NSColor) throws -> [Reading] {
        let host = NSView(frame: sidebar.bounds)
        host.wantsLayer = true
        host.layer?.backgroundColor = window.cgColor
        host.addSubview(sidebar)
        let size = sidebar.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try inks(in: sidebar).flatMap { view, words, inks in
            let ground = try self.ground(under: host.convert(view.bounds, from: view), in: bitmap)
            return inks.map { ink in
                Reading(words: words, ink: ink, ground: ground, ratio: ratio(ink, on: ground))
            }
        }
    }

    /// Every label, chip and button shown, with the colours of its words.
    private func inks(in view: NSView) -> [(view: NSView, words: String, inks: [NSColor])] {
        guard !view.isHidden, view.alphaValue > 0 else { return [] }
        func inks(_ text: NSAttributedString) -> [NSColor] {
            var inks: [NSColor] = []
            text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                let words = text.attributedSubstring(from: range).string.filter { !$0.isWhitespace && $0 != "\u{FFFC}" }
                if let ink = value as? NSColor, !words.isEmpty, !inks.contains(ink) { inks.append(ink) }
            }
            return inks
        }
        switch view {
        case let label as NSTextField:
            return [(label, label.stringValue, inks(label.attributedStringValue))]
        case let button as NSButton:
            return [(button, button.title, inks(button.attributedTitle))]
        case let badge as SidebarBadgeView where badge.textColor != .clear && (!badge.hidesUntilHover || badge.isCardHovered):
            return [(badge, badge.accessibilityLabel() ?? "chip", [badge.isHovered ? badge.hoverTextColor ?? badge.textColor : badge.textColor])]
        default:
            return view.subviews.flatMap(self.inks)
        }
    }

    /// The commonest colour there: what the words lie on.
    private func ground(under frame: NSRect, in bitmap: NSBitmapImageRep) throws -> NSColor {
        let area = frame.intersection(NSRect(origin: .zero, size: bitmap.size)).integral
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        var counts: [UInt32: Int] = [:]
        for y in Int(bitmap.size.height - area.maxY)..<Int(bitmap.size.height - area.minY) {
            for x in Int(area.minX)..<Int(area.maxX) {
                let pixel = bytes + y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                counts[UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]), default: 0] += 1
            }
        }
        return NSColor(hex: try XCTUnwrap(counts.max { $0.value < $1.value }).key)
    }

    private func ratio(_ ink: NSColor, on ground: NSColor) -> CGFloat {
        let (one, other) = (luminance(Theme.Color.tint(ink, ink.alphaComponent, over: ground)) + 0.05, luminance(ground) + 0.05)
        return max(one, other) / min(one, other)
    }

    private func luminance(_ color: NSColor) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    // MARK: - Rows

    private func sidebar() -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 2600))
        sidebar.animates = false
        sidebar.isExpanded = true
        sidebar.onOpenProduct = {}
        sidebar.onOpenKnowledge = {}
        sidebar.navigation = SidebarNavigation(waitingBricks: 3, hasHistory: false)
        sidebar.onboardingChecklist = OnboardingChecklist(
            agents: AgentCLIAvailability(claudePath: nil, codexPath: nil), skills: .missing,
            hooks: AgentHooksStatus(claude: true, codex: true, installsHooks: true)
        )
        sidebar.catchUp = SidebarCatchUp(
            since: "since 12:40",
            rows: [.asks, .broken, .done, .working].map { SidebarCatchUp.Row(workspaceID: "\($0)", title: "Task", kind: $0, text: "Its line") },
            otherSpaces: []
        )
        return sidebar
    }

    private func show(_ rows: [WorkspaceInfo], in sidebar: SidebarView) {
        let space = ProfileInfo(
            id: WorkspaceProfile.defaultID, name: "Nirux", colorHex: "#A5D46A", isActive: true, workspaceCount: rows.count,
            taskCount: rows.count, attention: nil, weekTokens: 137_000_000
        )
        sidebar.update(profiles: [space], workspaces: rows)
        sidebar.layoutSubtreeIfNeeded()
    }

    private func rows(selected: String) -> [WorkspaceInfo] {
        func row(
            _ index: Int, _ title: String, _ columns: [ColumnInfo] = [], pull: PRInfo? = nil, goal: String? = nil, blocker: String? = nil,
            _ change: (inout WorkspaceInfo) -> Void = { _ in }
        ) -> WorkspaceInfo {
            var info = WorkspaceInfo(
                id: title, index: index, title: title, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: columns.count,
                focusedColumn: 0, gitBranch: "feat/row", notification: nil, isActive: title == selected, columns: columns, prInfo: pull,
                diffStats: "7 files changed, 214 insertions(+), 38 deletions(-)", purpose: goal, nextStep: nil, blocker: blocker,
                phase: .active, lastSummary: nil, lastActivityAt: 1
            )
            change(&info)
            return info
        }

        var question = column(.needsAttention, reason: .askedInReply("Keep the old format?"))
        question.turnQuestion = SidebarTurnQuestion(text: "Keep the old format?", turnEndedAt: 0, isYesNo: true, columnID: UUID())
        var listed = column(.needsAttention, reason: .askedInReply("Which one?"))
        listed.turnQuestion = SidebarTurnQuestion(
            text: "Which one?", turnEndedAt: 0, isYesNo: false, columnID: UUID(), choices: ["Roses", "Mint"].map { TurnEndChoice(marker: "1.", text: $0) }
        )
        var asks = column(.working, index: 1)
        asks.missionQuestion = SidebarMissionQuestion(questionID: "q", parentTitle: "Lead", text: "Which version?", handOff: nil, askedAt: 0)
        var dialog = column(.needsAttention, reason: .question("Which database?"))
        dialog.dialog = AgentDialog(questions: [.init(text: "Which database?", options: [.init(label: "Local", detail: "Safe to wipe")])])
        var permission = column(.needsAttention, reason: .permission(tool: "Bash", summary: "npm run migrate"))
        var request = AgentPermissionRequest(toolName: "Bash", summary: "npm run migrate", key: "k", agentID: nil, sessionID: "s", requestedAt: 0)
        request.approval = PermissionApprovalTicket(requestID: "r", deadline: 100, text: "npm run migrate")
        permission.permissionApproval = SidebarPermissionApproval(request, now: 1)
        var sending = permission
        request.approval?.sent = .allow
        request.approval?.sentAt = 1
        sending.permissionApproval = SidebarPermissionApproval(request, now: 1)
        var handed = column()
        handed.missionQuestion = SidebarMissionQuestion(
            questionID: "q", parentTitle: "Lead", text: "Publish now?", handOff: .parentDidNotAnswer, askedAt: 0, kind: .decision,
            recommendation: "Publish now"
        )
        var stopped = column(.needsAttention, reason: .apiError(kind: "overloaded", detail: "Overloaded"))
        stopped.stuck = .stoppedOnError(kind: "overloaded", detail: "Overloaded", failedAt: 0, resume: .offered)
        let broken = column(.needsAttention, reason: .apiError(kind: "overloaded", detail: "Overloaded"), index: 1)
        var several = column(.working)
        let place = SidebarAgent.Place(columnID: UUID(), agentID: "shown")
        several.agents = [SidebarAgent(name: "Main agent", state: .atRest), SidebarAgent(name: "Shown", state: .ended, place: place, isShown: true)]
            + (0..<9).map { SidebarAgent(name: "Agent \($0)", state: $0 == 0 ? .needsYou : .working) }
        var paused = column()
        paused.deferredAgent = SidebarDeferredAgent(agent: .claude, summary: "last turn done", columnID: UUID())

        let overBudget = SidebarTaskUsage(UsageReport(sessions: [UsageSession(
            key: UsageSessionKey(.claude, "s"), attribution: UsageAttribution(spaceID: "space", taskID: "task"),
            events: [UsageEvent(timestamp: 0, model: "claude-opus-5-5", counts: TokenCounts(input: 9_000_000))]
        )], now: 1), taskID: "task", budget: 1)

        let steps = [
            SidebarPlanStep(title: "Read the file", isDone: true, isForUser: false),
            SidebarPlanStep(title: "Pick the delimiter", isDone: false, isForUser: true),
        ]

        /// All that an agent's line can hold.
        func full(_ info: inout WorkspaceInfo) {
            info.isResident = true
            info.character = AgentCharacter(shape: .drop, light: .sky)
            info.reviewBadges = ReviewBadges(runs: [.codeReview: ReviewRun(head: "a", at: 1)], head: "b")
            info.pullSummary = pulls("P-9", issue: .failed)
            info.mergedCleanup = .inProgress
            info.planSteps = steps
        }

        return [
            row(0, "Lead") { $0.isLead = true; $0.leadsAgents = true; $0.leadReview = LeadReview(brokenProofs: 0, bricks: 4, rules: 2) },
            row(1, "Watchdog") {
                $0.isResident = true
                $0.character = AgentCharacter(shape: .drop, light: .sky)
                $0.wake = SidebarWake(state: .next, line: "Next: Dec 26 · renewal", when: "Dec 26", at: 1)
            },
            row(10, "Taxes") {
                $0.isResident = true
                $0.character = AgentCharacter(shape: .drop, light: .sky)
                $0.talk = SidebarTalk(questionID: "q", answerer: "Moving", line: "wants to ask Moving", consent: .init(
                    questionID: "q", asker: "Taxes", answerer: "Moving", subject: "Deductible amounts", fields: "“year”: “2026”"
                ))
            },
            row(11, "Garden", [listed, column(index: 1)]) {
                $0.isResident = true
                $0.character = AgentCharacter(shape: .drop, light: .sky)
            },
            row(14, "Upkeep", [several, asks, column(.needsAttention, reason: .turnFinished, index: 2)], pull: pull(1362, ci: "PENDING"), full),
            row(15, "Harvest", [question, broken, column(index: 2)], pull: pull(1363, ci: "FAILURE"), full),
            row(2, "Search speed", [several], pull: pull(1360, ci: "PENDING"), goal: "Results in under 100 ms") {
                $0.pullSummary = pulls("P-14")
            },
            row(3, "Import CSV files", [question, column(index: 1)], goal: "Let people bring their contacts") { $0.planSteps = steps },
            row(4, "Clean the database", [permission]),
            row(12, "Drop the table", [sending]),
            row(13, "Choose a database", [dialog]),
            row(5, "Launch page", [handed]),
            row(6, "Wake from sleep", [stopped]),
            row(7, "Login page", [column()], pull: pull(1361, ci: "FAILURE")) { $0.pullSummary = pulls("P-9", issue: .failed) },
            row(8, "Billing emails", [column()], blocker: "A maintainer has to add this repository"),
            row(9, "Offline mode", [paused], pull: pull(1354, .merged, ci: "SUCCESS")) { $0.mergedCleanup = .available },
            row(16, "Year in review", [column()]) { $0.usage = overBudget },
            row(17, "Charts", [permission]) { $0.parentTitle = "Year in review" },
        ]
    }

    private func column(_ status: AgentStatus = .idle, reason: AgentAttentionReason? = nil, index: Int = 0) -> ColumnInfo {
        ColumnInfo(
            index: index, processName: "claude", abbreviatedCwd: nil, isFocused: index == 0, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: status, isEditor: false, editorFileName: nil, attentionReason: reason
        )
    }

    private func pull(_ number: Int, _ state: GitHub.PullRequestState = .open, ci: String) -> PRInfo {
        PRInfo(
            number: number, state: state, isDraft: false, ciStatus: ci, checks: [], reviewDecision: nil, mergeable: nil,
            url: "https://example.test/pull/\(number)", additions: nil, deletions: nil, changedFiles: nil
        )
    }

    private func pulls(_ reference: String, issue: SessionPullRequests.Status? = nil) -> SessionPullRequests.Summary {
        .init(count: 1, references: [reference], taskIssues: [], currentIssue: issue.map { .init(reference: reference, status: $0, cached: false) }, otherIssue: nil)
    }
}
