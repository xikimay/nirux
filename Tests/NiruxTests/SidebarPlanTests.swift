import AppKit
import XCTest
@testable import Nirux

/// The day plan in the sidebar (SidebarView+Plan): one list, the tasks in no feature first, one feature open, and
/// without the plan the list as it was.
@MainActor
final class SidebarPlanTests: XCTestCase {
    private func row(
        _ id: String, index: Int, lead: Bool = false, asks: Bool = false, active: Bool = false, parent: String? = nil, next: String? = nil,
        pr: PRInfo? = nil, column agent: ColumnInfo? = nil
    ) -> WorkspaceInfo {
        let column = ColumnInfo(
            index: 0, processName: "claude", abbreviatedCwd: "~/app", isFocused: false, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: asks ? .needsAttention : .idle, isEditor: false, editorFileName: nil,
            attentionReason: asks ? .question("Which date?") : nil
        )
        var info = WorkspaceInfo(
            id: id, index: index, title: id.capitalized, profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 1, focusedColumn: 0, gitBranch: "feat/\(id)", notification: nil, isActive: active, columns: [agent ?? column],
            prInfo: pr, diffStats: nil, purpose: nil, nextStep: next, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.isLead = lead
        info.parentTitle = parent
        return info
    }

    private var rows: [WorkspaceInfo] {
        [
            row("lead", index: 0, lead: true), row("checkout", index: 1), row("export", index: 2, asks: true),
            row("fonts", index: 3, parent: "Export"), row("last", index: 4)
        ]
    }

    private func plan() throws -> Plan {
        var plan = Plan()
        try plan.add(Plan.Line(id: "f1", kind: .feature, title: "Export PDF", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "s1", kind: .session, title: "Export", by: .lead, at: 1, workspaceID: "export"), to: .under("f1"))
        try plan.add(Plan.Line(id: "l1", kind: .lead, title: "Check the renders", by: .lead, at: 1), to: .under("f1"))
        try plan.add(Plan.Line(id: "t1", kind: .todo, title: "Reply to the printer", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "l2", kind: .lead, title: "Run the noon train", by: .lead, at: 1), to: .top)
        return plan
    }

    func testFirstRefreshAfterFourRollsOnlyAnEnabledSpaceEvenWhenItsFileDidNotChange() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = DayPlanFiles(stateDirectory: folder)
        let store = try XCTUnwrap(Plan.Store(spaceID: "export", stateDirectory: folder))
        let day = Plan.Day(at: Date())
        try store.update { plan in
            try plan.add(.init(id: "a", kind: .todo, title: "Review PDF", by: .user, at: 0), to: .top)
            try plan.check("a", by: .user, at: day.start - 2)
        }
        let defaults = try XCTUnwrap(SpaceDefaultsStore(spaceID: "export", stateDirectory: folder))
        _ = try defaults.save(SpaceDefaults(dayPlan: true)).get()
        func refresh(_ time: TimeInterval) -> Plan.DayReading? {
            files.reading(ofSpace: "export", at: Date(timeIntervalSince1970: time))
        }
        XCTAssertEqual(refresh(day.start - 1)?.active.lines.map(\.id), ["a"])
        XCTAssertEqual(refresh(day.start)?.yesterday.map(\.title), ["Review PDF"])
        _ = try defaults.save(SpaceDefaults()).get()
        XCTAssertNil(refresh(day.end))
        XCTAssertNotNil(store.load().plan.line("a"))
        _ = try defaults.save(SpaceDefaults(dayPlan: true)).get()
        XCTAssertEqual(refresh(day.end)?.yesterday.count, 0)
        XCTAssertNil(store.load().plan.line("a"))
        XCTAssertEqual(try store.history().map(\.title), ["Review PDF"])
    }

    func testDoneYesterdayUnfoldsAtTheEndOfThePlanWithTheFeatureAndSteps() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        let day = Plan.Day(at: Date())
        var plan = try plan()
        try plan.add(.init(id: "step", kind: .step, title: "Verify the PDF", by: .lead, at: 1), to: .under("l1"))
        try plan.check("l1", by: .lead, at: day.start - 1)
        let reading = plan.reading(on: day)
        sidebar.showPlan(reading, inSpace: "export")
        sidebar.update(profiles: [], workspaces: rows)
        func texts() -> [String] { labels(sidebar).map(\.text) }
        let header = "Done Yesterday · 1"
        let completed = "Check the renders · Export PDF"
        XCTAssertTrue(texts().contains(header))
        XCTAssertFalse(texts().contains(completed))
        let control = try XCTUnwrap(sidebar.contentDocumentView.subviews.compactMap { $0 as? SidebarSectionToggleView }
            .first { $0.accessibilityLabel() == header })
        XCTAssertTrue(control.accessibilityPerformPress())
        sidebar.toggleFeature("f1")
        XCTAssertFalse(sidebar.foldedFeatures.contains("f1"), "open: the line checked yesterday left it")
        let shown = texts()
        XCTAssertLessThan(try XCTUnwrap(shown.firstIndex(of: "Reply to the printer")), try XCTUnwrap(shown.firstIndex(of: header)))
        XCTAssertLessThan(try XCTUnwrap(shown.firstIndex(of: completed)), try XCTUnwrap(shown.firstIndex(of: "Verify the PDF")))
        XCTAssertFalse(shown.contains("Check the renders"))
        sidebar.showPlan(nil, inSpace: "export")
        sidebar.renderNow()
        XCTAssertFalse(texts().contains(header))
        sidebar.showPlan(reading, inSpace: "other")
        sidebar.renderNow()
        XCTAssertTrue(texts().contains(header))
        XCTAssertFalse(texts().contains(completed))
    }

    /// The labels from the top down, and where each starts.
    private func labels(_ sidebar: SidebarView) -> [(text: String, x: CGFloat)] {
        sidebar.contentDocumentView.subviews.compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden && !$0.stringValue.isEmpty }
            .sorted { $0.frame.maxY > $1.frame.maxY }
            .map { ($0.stringValue, $0.frame.minX) }
    }

    /// The Tasks header's "+" is New Task at once without the day plan; with it, a menu of New Task…, New To-Do and
    /// New Feature.
    func testTheTasksPlusOffersATaskAToDoOrAFeatureWithThePlan() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        var tasks = 0
        sidebar.onNewWorkspace = { tasks += 1 }
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertNil(sidebar.planAddButton, "no menu without the day plan")
        XCTAssertTrue(try XCTUnwrap(sidebar.newTaskButton).accessibilityPerformPress())
        XCTAssertEqual(tasks, 1, "New Task at once")
        sidebar.plan = try plan()
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertNil(sidebar.newTaskButton, "one header")
        XCTAssertTrue(sidebar.hitAreas.contains { if case .planAdd = $0.region { true } else { false } })
        let menu = sidebar.addToPlanMenu()
        XCTAssertEqual(menu.items.map(\.title), ["New Task…", "New To-Do", "New Feature"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(tasks, 2)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .feature))
        menu.performActionForItem(at: 1)
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .toDo))
    }

    /// The field, at the end of the plan: Return adds a to-do and stays for the next one, Tab makes the next a step of the
    /// line above and Shift-Tab a to-do again; a refused line keeps its text, through another "+" too; a new feature
    /// takes the next to-do; an empty Return or Escape ends, with the keyboard back where the user types.
    func testTheFieldAddsToDosAndStepsThenEnds() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = try plan()
        sidebar.update(profiles: [], workspaces: rows)
        var added: [(SidebarView.PlanComposer, String)] = []
        var answer: String? = "n1"
        sidebar.onAddPlanLine = {
            added.append(($0, $1))
            return answer
        }
        var keyboardBack = 0
        sidebar.onPlanFieldEnded = { keyboardBack += 1 }
        func press(_ selector: Selector) {
            XCTAssertTrue(sidebar.control(sidebar.planField, textView: NSTextView(), doCommandBy: selector))
        }
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        XCTAssertTrue(sidebar.planField.superview === sidebar.contentDocumentView)
        let toDo = try XCTUnwrap(sidebar.contentDocumentView.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Reply to the printer" })
        XCTAssertLessThan(sidebar.planField.frame.maxY, toDo.frame.minY, "under the loose to-do, at the end of the plan")
        let topX = sidebar.planField.frame.minX
        sidebar.planField.stringValue = "Call the printer"
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(added.last?.0, SidebarView.PlanComposer(kind: .toDo))
        XCTAssertEqual(added.last?.1, "Call the printer")
        XCTAssertEqual(sidebar.planField.stringValue, "")
        XCTAssertNotNil(sidebar.planComposer, "it stays for the next one")

        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(sidebar.planComposer?.under, "t1", "a step of the loose to-do, the row above")
        XCTAssertGreaterThan(sidebar.planField.frame.minX, topX, "a step, under the line above")
        answer = nil
        sidebar.planField.stringValue = "Ask for the quote"
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(added.last?.0.under, "t1")
        XCTAssertEqual(sidebar.planField.stringValue, "Ask for the quote", "refused: the text stays")
        press(#selector(NSResponder.insertBacktab(_:)))
        XCTAssertNil(sidebar.planComposer?.under)

        sidebar.compose(SidebarView.PlanComposer(kind: .feature))
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .toDo), "refused, the text stays where it was typed")
        XCTAssertEqual(sidebar.planField.stringValue, "Ask for the quote")
        answer = "n2"
        sidebar.compose(SidebarView.PlanComposer(kind: .feature))
        XCTAssertEqual(added.last?.1, "Ask for the quote", "what was typed goes in before the field moves")
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .feature))
        XCTAssertEqual(sidebar.planField.stringValue, "")

        answer = "f9"
        sidebar.planField.stringValue = "Sync"
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .toDo, featureID: "f9"), "the new feature's first to-do")
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertNil(sidebar.planComposer, "an empty Return ends")
        XCTAssertEqual(keyboardBack, 1)
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        sidebar.planField.stringValue = "Not this one"
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(sidebar.planComposer)
        XCTAssertNil(sidebar.planField.superview)
        XCTAssertEqual(keyboardBack, 2)
        XCTAssertNotEqual(added.last?.1, "Not this one", "Escape drops what was typed")
    }

    /// Tab makes a step of the row above the field: in a feature, its last line; in an empty one, none. A click away
    /// adds what was typed, or keeps it in the field when Nirux refuses it; so do the sidebar folding and another space
    /// coming on screen, which the line doesn't follow.
    func testTheFieldWritesUnderTheRowAboveAndKeepsWhatWasTyped() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "f2", kind: .feature, title: "Empty", by: .user, at: 1), to: .top)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = plan
        let space = { (id: String) in
            ProfileInfo(id: id, name: id, colorHex: "#7AA2F7", isActive: true, workspaceCount: 1, taskCount: 1, attention: nil)
        }
        sidebar.update(profiles: [space("a")], workspaces: rows)
        var added: [(SidebarView.PlanComposer, String)] = []
        var answer: String?
        sidebar.onAddPlanLine = {
            added.append(($0, $1))
            return answer
        }
        func press(_ selector: Selector) {
            XCTAssertTrue(sidebar.control(sidebar.planField, textView: NSTextView(), doCommandBy: selector))
        }
        let clickAway = Notification(name: NSControl.textDidEndEditingNotification, object: sidebar.planField)

        sidebar.compose(SidebarView.PlanComposer(kind: .toDo, featureID: "f1"))
        XCTAssertEqual(sidebar.planComposer?.spaceID, "a")
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(sidebar.planComposer?.under, "l1", "the feature's last row")
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo, featureID: "f2"))
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertNil(sidebar.planComposer?.under, "no row above in an empty feature")

        sidebar.planField.stringValue = "Pick a name"
        sidebar.controlTextDidEndEditing(clickAway)
        waitUntil("what was typed goes in") { added.last?.1 == "Pick a name" }
        XCTAssertNotNil(sidebar.planComposer, "refused: the field stays")
        XCTAssertEqual(sidebar.planField.stringValue, "Pick a name")
        answer = "n1"
        sidebar.controlTextDidEndEditing(clickAway)
        waitUntil("the field goes") { sidebar.planComposer == nil }
        XCTAssertEqual(added.count, 2)

        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        sidebar.planField.stringValue = "Call the printer"
        sidebar.isExpanded = false
        XCTAssertEqual(added.last?.1, "Call the printer", "the sidebar folded: what was typed goes in")
        XCTAssertNil(sidebar.planComposer)
        sidebar.isExpanded = true

        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        sidebar.planField.stringValue = "Book the room"
        sidebar.update(profiles: [space("b")], workspaces: rows)
        XCTAssertEqual(added.last?.1, "Book the room")
        XCTAssertEqual(added.last?.0.spaceID, "a", "into the space it was typed in")
        XCTAssertNil(sidebar.planComposer)
        sidebar.update(profiles: [space("a")], workspaces: rows)

        answer = nil
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        sidebar.planField.stringValue = "Pick the paper"
        sidebar.isExpanded = false
        XCTAssertEqual(added.last?.1, "Pick the paper")
        XCTAssertNotNil(sidebar.planComposer, "refused: the line waits")
        XCTAssertNil(sidebar.planField.superview, "no field in a folded list")
        sidebar.isExpanded = true
        XCTAssertTrue(sidebar.planField.superview === sidebar.contentDocumentView)
        XCTAssertEqual(sidebar.planField.stringValue, "Pick the paper", "back with the list")
        sidebar.update(profiles: [space("b")], workspaces: rows)
        XCTAssertNil(sidebar.planField.superview, "not in another space")
        sidebar.update(profiles: [space("a")], workspaces: rows)
        XCTAssertTrue(sidebar.planField.superview === sidebar.contentDocumentView)
        XCTAssertEqual(sidebar.planField.stringValue, "Pick the paper", "back with its space")

        sidebar.compose(SidebarView.PlanComposer(kind: .toDo, featureID: "f2"))
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .toDo, spaceID: "a"), "refused, the field stays where it was")
        sidebar.planField.stringValue = ""
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo, featureID: "f2"))
        try plan.remove("f2", by: .user)
        sidebar.plan = plan
        sidebar.update(profiles: [space("a")], workspaces: rows)
        XCTAssertNil(sidebar.shownComposer?.featureID, "its feature went: at the end of the plan")
        XCTAssertTrue(sidebar.planField.superview === sidebar.contentDocumentView)
    }

    /// Tab takes the nearest row above the field that has a line: a sub-task with none gives its task's. Without a Lead
    /// row, the Lead's lines keep their place in the plan, and the field comes after them.
    func testTabTakesTheNearestRowWithALineAfterTheLeadsLines() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "f1", kind: .feature, title: "Export PDF", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "s1", kind: .session, title: "Export", by: .lead, at: 1, workspaceID: "export"), to: .under("f1"))
        try plan.add(Plan.Line(id: "l2", kind: .lead, title: "Run the noon train", by: .lead, at: 1), to: .top)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows.filter { !$0.isLead })
        func press(_ selector: Selector) {
            XCTAssertTrue(sidebar.control(sidebar.planField, textView: NSTextView(), doCommandBy: selector))
        }
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo, featureID: "f1"))
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(sidebar.planComposer?.under, "s1", "under Export, whose sub-task Fonts has no line")
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        let lead = try XCTUnwrap(sidebar.contentDocumentView.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Run the noon train" })
        XCTAssertLessThan(sidebar.planField.frame.maxY, lead.frame.minY, "after the Lead's lines")
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(sidebar.planComposer?.under, "l2")
    }

    /// A refused line keeps the field: a "+" then gives it the keyboard again instead of opening another.
    func testARefusedLineKeepsTheFieldAndTakesTheKeyboardBack() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = sidebar
        sidebar.isExpanded = true
        sidebar.plan = try plan()
        sidebar.update(profiles: [], workspaces: rows)
        var tries = 0
        sidebar.onAddPlanLine = { _, _ in
            tries += 1
            return nil
        }
        let field = sidebar.planField
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        XCTAssertTrue(window.firstResponder === field.currentEditor())
        try XCTUnwrap(field.currentEditor() as? NSTextView).insertText("Pick the paper", replacementRange: NSRange(location: NSNotFound, length: 0))
        window.makeFirstResponder(nil)
        waitUntil("the click away tries the line") { tries == 1 }
        XCTAssertNotNil(sidebar.planComposer, "refused: the field stays")
        XCTAssertNil(field.currentEditor())
        sidebar.compose(SidebarView.PlanComposer(kind: .feature))
        XCTAssertEqual(sidebar.planComposer?.kind, .toDo)
        XCTAssertTrue(window.firstResponder === field.currentEditor(), "the field has the keyboard again")
        XCTAssertEqual(field.stringValue, "Pick the paper")
    }

    /// A feature row's "+" shows while the pointer is over the row, and lights under it.
    func testAFeaturesPlusShowsUnderThePointer() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = sidebar
        sidebar.isExpanded = true
        sidebar.plan = try plan()
        sidebar.update(profiles: [], workspaces: rows)
        sidebar.layoutSubtreeIfNeeded()
        func move(to region: (SidebarHitRegion) -> Bool) throws {
            let area = try XCTUnwrap(sidebar.hitAreas.first { region($0.region) })
            let point = sidebar.contentDocumentView.convert(NSPoint(x: area.frame.midX, y: area.frame.midY), to: nil)
            sidebar.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            )))
        }
        let plus = try XCTUnwrap(sidebar.featurePlusViews["f1"])
        XCTAssertFalse(plus.isCardHovered)
        try move { if case .featureFold("f1") = $0 { true } else { false } }
        XCTAssertTrue(plus.isCardHovered, "over its row")
        XCTAssertFalse(plus.isHovered)
        try move { if case .planCompose("f1") = $0 { true } else { false } }
        XCTAssertTrue(plus.isCardHovered)
        XCTAssertTrue(plus.isHovered, "under the pointer")
    }

    /// A to-do lists its steps under it; its box and its steps check by a click or VoiceOver's press, as the user's step
    /// in a task's list does. A feature row's "+" writes a to-do at its end, unfolding it.
    func testAToDosStepsShowAndCheckAndAFeaturesPlusWritesInIt() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "p1", kind: .step, title: "Ask for the quote", by: .user, at: 1, isForUser: true), to: .under("t1"))
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertTrue(labels(sidebar).map(\.text).contains("Ask for the quote"))
        var checked: [String] = []
        sidebar.onCheckPlanLine = { checked.append($0) }
        let buttons = sidebar.contentDocumentView.subviews.compactMap { $0 as? SidebarSectionToggleView }
        for label in ["Check “Reply to the printer”", "Check “Ask for the quote”"] {
            XCTAssertTrue(try XCTUnwrap(buttons.first { $0.accessibilityLabel() == label }, label).accessibilityPerformPress())
        }
        XCTAssertEqual(checked, ["t1", "p1"])
        XCTAssertTrue(sidebar.hitAreas.contains { if case .planCheck("p1") = $0.region { true } else { false } }, "a click too")

        let steps = SidebarPlanRowRenderer.stepViews(
            [SidebarPlanStep(title: "Pick the delimiter", isDone: false, isForUser: true, id: "u1")], x: 0, maxX: 240, top: 100, agentWorks: true,
            onCheck: { checked.append($0) }
        )
        let step = try XCTUnwrap(steps.views.compactMap { $0 as? SidebarSectionToggleView }.first)
        XCTAssertEqual(step.accessibilityLabel(), "Check “Pick the delimiter”")
        XCTAssertTrue(step.accessibilityPerformPress())
        XCTAssertEqual(checked.last, "u1")
        XCTAssertTrue(steps.hitAreas.contains { if case .planCheck("u1") = $0.region { true } else { false } })

        XCTAssertTrue(sidebar.foldedFeatures.contains("f1"), "nothing on screen")
        XCTAssertTrue(try XCTUnwrap(sidebar.featurePlusViews["f1"]).accessibilityPerformPress())
        XCTAssertEqual(sidebar.planComposer, SidebarView.PlanComposer(kind: .toDo, featureID: "f1"))
        XCTAssertFalse(sidebar.foldedFeatures.contains("f1"), "opened to write in it")
    }

    /// A to-do, a Lead line, a planned session and their steps take a right-click, as a feature's row does: Make It a
    /// Task… on a to-do, a Lead line or a step (a planned session has its Start), Delete on all.
    func testALinesMenuMakesItATaskOrDeletesIt() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "p1", kind: .step, title: "Ask for the quote", by: .user, at: 1, isForUser: true), to: .under("t1"))
        try plan.add(Plan.Line(id: "s9", kind: .session, title: "Embed the fonts", by: .lead, at: 1), to: .top)
        try plan.add(Plan.Line(id: "p2", kind: .step, title: "Find the number", by: .user, at: 1, isForUser: true), to: .under("t1"))
        try plan.check("p2", by: .user, at: 2)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = sidebar
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        sidebar.layoutSubtreeIfNeeded()
        var started: [String] = []
        var deleted: [String] = []
        sidebar.onStartTaskFromLine = { started.append($0) }
        sidebar.onDeletePlanLine = { deleted.append($0) }
        func items(at region: (SidebarHitRegion) -> Bool) throws -> [String] {
            let area = try XCTUnwrap(sidebar.hitAreas.first { region($0.region) })
            let point = sidebar.contentDocumentView.convert(NSPoint(x: area.frame.midX, y: area.frame.midY), to: nil)
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            return try XCTUnwrap(sidebar.menu(for: click)).items.map(\.title)
        }
        for id in ["t1", "p1", "l2"] {
            XCTAssertEqual(try items { if case .planLine(id) = $0 { true } else { false } }, ["Make It a Task…", "Delete"], id)
        }
        XCTAssertEqual(try items { if case .planLine("s9") = $0 { true } else { false } }, ["Delete"])
        XCTAssertEqual(try items { if case .planStart("s9") = $0 { true } else { false } }, ["Delete"], "on its Start too")
        XCTAssertEqual(try items { if case .planCheck("t1") = $0 { true } else { false } }, ["Make It a Task…", "Delete"], "on its box too")
        XCTAssertEqual(try items { if case .planLine("p2") = $0 { true } else { false } }, ["Delete"], "a checked step takes no task")
        XCTAssertEqual(try items { if case .featureFold("f1") = $0 { true } else { false } }, ["Delete"])
        let menu = try XCTUnwrap(sidebar.planLineMenu("t1"))
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 1)
        XCTAssertEqual(started, ["t1"])
        XCTAssertEqual(deleted, ["t1"])

        var selected = WorkspaceInfo(
            id: "checkout", index: 1, title: "Checkout", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: "feat/checkout", notification: nil, isActive: true, columns: [],
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        selected.planSteps = [SidebarPlanStep(title: "Check the render", isDone: false, isForUser: true, id: "u1")]
        sidebar.update(profiles: [], workspaces: rows.map { $0.id == "checkout" ? selected : $0 })
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertNotEqual(try items { if case .planCheck("u1") = $0 { true } else { false } }, ["Make It a Task…", "Delete"], "a task's own step keeps its task's menu")
    }

    /// Delete names what goes with the line besides it: the Lead's proposals under it, the sessions waiting for it.
    func testDeleteNamesWhatGoesWithTheLine() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "t", kind: .todo, title: "Call the printer", by: .user, at: 1), to: .top)
        try plan.propose(Plan.Line(id: "q", kind: .step, title: "Ask for the quote", by: .lead, at: 1), to: .under("t"))
        try plan.add(Plan.Line(id: "s", kind: .session, title: "Print the flyers", by: .lead, at: 1, after: "t"), to: .top)
        let taken = try XCTUnwrap(plan.removal(of: "t"))
        XCTAssertEqual(NiruxShellView.removalText(taken), "The Lead's proposal under it goes too. “Print the flyers” waits for it: then for your Start instead.")
    }

    /// A dragged line can go first or after any block of a feature or of the plan's own lines, a feature among the
    /// plan's own lines only, a task in a feature or among the tasks in no feature; where it already is isn't offered.
    func testADraggedLineFeatureOrTaskIsOfferedEveryOtherPlace() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        let plan = try plan()
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        sidebar.toggleFeature("f1")
        let measured = { (item: SidebarPlanDrag.Item) in
            SidebarPlanDrop.drops(
                for: item, plan: sidebar.builtPlanRows, planTop: sidebar.planTop, tasks: sidebar.builtTaskRows, tasksTop: sidebar.tasksTop,
                in: plan, leadRow: true, underLead: sidebar.builtLeadLines
            )
        }
        let places = { (item: SidebarPlanDrag.Item) in Set(measured(item).drops.map { "\($0.place) \($0.after ?? "first")" }) }
        XCTAssertEqual(places(.line("t1")), ["top first", "feature(\"f1\") first", "feature(\"f1\") s1", "feature(\"f1\") l1"], "its own place has no other slot")
        XCTAssertEqual(places(.line("l1")), ["top t1", "top l2", "feature(\"f1\") first"], "a Lead line goes under the Lead's row or in a feature")
        XCTAssertEqual(places(.line("f1")), ["top t1"], "a feature goes among the plan's own lines")
        XCTAssertEqual(places(.task(workspaceID: "checkout")), ["feature(\"f1\") first", "feature(\"f1\") s1", "feature(\"f1\") l1", "tasks last"])
        XCTAssertEqual(places(.task(workspaceID: "export")), ["feature(\"f1\") l1", "tasks first", "tasks checkout", "tasks last"])
        let drops = measured(.task(workspaceID: "checkout")).drops
        XCTAssertEqual(drops.map(\.y), drops.map(\.y).sorted(by: >), "top down")
        let inFeature = try XCTUnwrap(drops.first { $0.place == .feature("f1") })
        XCTAssertGreaterThan(inFeature.x, SidebarExpandedMetrics.workspaceInsetX, "in a feature: indented")
        let tasks = try XCTUnwrap(drops.first { $0.place == .tasks })
        XCTAssertGreaterThan(tasks.y, inFeature.y, "above the plan")
        let feature = sidebar.builtPlanRows.prefix(4).map(\.frame).reduce(NSRect.null) { $0.union($1) }
        XCTAssertEqual(measured(.line("f1")).frame, feature, "a feature drags with its lines and tasks")
    }

    /// Dragged and dropped, a line moves where the drop line showed, a task's row into a feature and back out among the
    /// tasks (not when its line can't leave); a drag let go over its own row stays, and a press that doesn't drag
    /// clicks the task. An archived task keeps its own reorder.
    func testADroppedRowMovesInThePlan() throws {
        NSApplication.shared.discardEvents(matching: .any, before: nil)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = sidebar
        sidebar.clock = { 3_000 }
        sidebar.isExpanded = true
        let plan = try plan()
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.rowPressHolds = { _ in true }
        var moves: [String] = []
        sidebar.onMovePlanItem = { item, place, slot in
            moves.append("\(item) \(place) \(slot)")
            return true
        }
        var reordered: [[Int]] = []
        sidebar.onWorkspaceReordered = { reordered.append([$0, $1]) }
        var clicked: [Int] = []
        sidebar.onWorkspaceClicked = { clicked.append($0) }
        sidebar.onColumnClicked = { index, _ in clicked.append(index) }
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: sidebar.contentDocumentView.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ))
        }
        func drag(_ region: (SidebarHitRegion) -> Bool, to y: CGFloat?, x: CGFloat? = nil) throws {
            let start = try XCTUnwrap(sidebar.hitAreas.first { region($0.region) }).frame
            let from = NSPoint(x: start.midX, y: start.midY)
            let to = NSPoint(x: x ?? from.x, y: y ?? from.y)
            if y != nil {
                NSApp.postEvent(try event(.leftMouseDragged, at: NSPoint(x: from.x, y: from.y - 10)), atStart: false)
                NSApp.postEvent(try event(.leftMouseDragged, at: to), atStart: false)
            }
            NSApp.postEvent(try event(.leftMouseUp, at: to), atStart: false)
            sidebar.mouseDown(with: try event(.leftMouseDown, at: from))
        }
        var left: [String] = []
        var leaves = true
        sidebar.onTaskLeavesFeature = {
            left.append($0)
            return leaves
        }
        let drops = { (item: SidebarPlanDrag.Item) in
            SidebarPlanDrop.drops(
                for: item, plan: sidebar.builtPlanRows, planTop: sidebar.planTop, tasks: sidebar.builtTaskRows, tasksTop: sidebar.tasksTop,
                in: plan, leadRow: true, underLead: sidebar.builtLeadLines
            ).drops
        }
        // Into a folded feature: one place, its end, and it opens to show the line.
        XCTAssertTrue(sidebar.foldedFeatures.contains("f1"))
        let intoFolded = drops(.line("t1")).filter { $0.place == .feature("f1") }
        XCTAssertEqual(intoFolded.map(\.slot), [.last])
        try drag({ if case .planLine("t1") = $0 { true } else { false } }, to: try XCTUnwrap(intoFolded.first).y)
        XCTAssertEqual(moves, ["line(\"t1\") under(\"f1\") last"])
        XCTAssertFalse(sidebar.foldedFeatures.contains("f1"), "opened")
        moves = []

        let afterRenders = try XCTUnwrap(drops(.line("t1")).first { $0.after == "l1" })
        try drag({ if case .planLine("t1") = $0 { true } else { false } }, to: afterRenders.y)
        XCTAssertEqual(moves, ["line(\"t1\") under(\"f1\") after(\"l1\")"])
        XCTAssertNil(sidebar.planDrag)

        let first = try XCTUnwrap(drops(.task(workspaceID: "checkout")).first { $0.place == .feature("f1") })
        try drag({ if case .workspace(1) = $0 { true } else { false } }, to: first.y)
        XCTAssertEqual(moves.last, "task(workspaceID: \"checkout\") under(\"f1\") first")
        let afterExport = try XCTUnwrap(drops(.task(workspaceID: "checkout")).first { $0.place == .feature("f1") && $0.after == "s1" })
        try drag({ if case .workspace(1) = $0 { true } else { false } }, to: afterExport.y)
        XCTAssertEqual(moves.last, "task(workspaceID: \"checkout\") under(\"f1\") after(\"s1\")", "after a line of the feature")
        try drag({ if case .workspace(1) = $0 { true } else { false } }, to: nil)
        XCTAssertEqual(clicked, [1], "a press that doesn't drag clicks the task")
        let checkout = try XCTUnwrap(sidebar.hitAreas.first { if case .workspace(1) = $0.region { true } else { false } }).frame
        try drag({ if case .workspace(1) = $0 { true } else { false } }, to: checkout.midY - 3)
        XCTAssertEqual(moves.count, 3, "let go over its own row: it stays")
        XCTAssertEqual(clicked, [1])

        // Export is in a feature: dropped first among the tasks in no feature, it leaves it.
        let out = try XCTUnwrap(drops(.task(workspaceID: "export")).first { $0.place == .tasks && $0.after == nil })
        try drag({ if case .workspace(2) = $0 { true } else { false } }, to: out.y)
        XCTAssertEqual(left, ["export"])
        XCTAssertEqual(reordered, [[2, 0]], "first among the tasks")
        leaves = false
        try drag({ if case .workspace(2) = $0 { true } else { false } }, to: out.y)
        XCTAssertEqual(reordered.count, 1, "its line couldn't leave: no reorder either")
        XCTAssertEqual(moves.count, 3, "nor a move")

        // A feature drags among the plan's own lines; pressed without a drag, it folds.
        let afterReply = try XCTUnwrap(drops(.line("f1")).first { $0.after == "t1" })
        try drag({ if case .featureFold("f1") = $0 { true } else { false } }, to: afterReply.y)
        XCTAssertEqual(moves.last, "line(\"f1\") top after(\"t1\")")
        XCTAssertFalse(sidebar.foldedFeatures.contains("f1"))
        try drag({ if case .featureFold("f1") = $0 { true } else { false } }, to: nil)
        XCTAssertTrue(sidebar.foldedFeatures.contains("f1"))
        sidebar.toggleFeature("f1")

        var ordered = plan
        try ordered.add(.init(id: "between", kind: .todo, title: "Choose paper", by: .user, at: 1), to: .top)
        try ordered.add(.init(id: "l3", kind: .lead, title: "Review the proof", by: .lead, at: 1), to: .top)
        try ordered.add(.init(id: "step", kind: .step, title: "Check the cover", by: .lead, at: 1), to: .under("l3"))
        sidebar.plan = ordered
        sidebar.renderNow()
        sidebar.onMovePlanItem = { [weak sidebar] item, place, slot in
            guard case .line(let id) = item else { return false }
            do {
                try ordered.move(id, to: place, in: slot, by: .user, at: 2)
                sidebar?.plan = ordered
                return true
            } catch {
                XCTFail("Lead line drop refused: \(error)")
                return false
            }
        }
        let gap = SidebarExpandedMetrics.workspaceGap / 2
        let step = try XCTUnwrap(sidebar.hitAreas.first { if case .planLine("step") = $0.region { true } else { false } })
        try drag({ if case .planLine("l2") = $0 { true } else { false } }, to: step.frame.minY - gap)
        XCTAssertEqual(ordered.lines.map(\.id), ["f1", "t1", "between", "l3", "l2"])
        let firstLead = try XCTUnwrap(sidebar.hitAreas.first { if case .planLine("l3") = $0.region { true } else { false } })
        try drag({ if case .planLine("l2") = $0 { true } else { false } }, to: firstLead.frame.maxY + gap)
        XCTAssertEqual(ordered.lines.map(\.id), ["f1", "t1", "between", "l2", "l3"])

        var archived = row("old", index: 9)
        archived = WorkspaceInfo(
            id: "old", index: 9, title: "Old", profileID: WorkspaceProfile.defaultID, isInactive: true, columnCount: 0, focusedColumn: 0,
            gitBranch: nil, notification: nil, isActive: false, columns: [], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil,
            blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        sidebar.update(profiles: [], workspaces: rows + [archived])
        XCTAssertNil(sidebar.planDragItem(at: .workspace(9)))
    }

    /// Two drops at the same height (a feature's end, the first place after it) go by the pointer's side of the
    /// feature's indent; where a feature task goes among the tasks counts the features' tasks in the store's order.
    func testADropAtAFeaturesEndGoesByThePointersSide() throws {
        let inset = SidebarExpandedMetrics.workspaceInsetX
        let inFeature = SidebarPlanDrop(place: .feature("f1"), slot: .after("l1"), y: 100, x: inset + SidebarExpandedMetrics.nestIndent)
        let tasks = SidebarPlanDrop(place: .tasks, slot: .first, y: 100.2, x: inset)
        let away = NSRect(x: 0, y: 400, width: 200, height: 40)
        XCTAssertEqual(SidebarPlanDrop.nearest([inFeature, tasks], to: NSPoint(x: inset + 2, y: 101), staying: away), tasks)
        XCTAssertEqual(SidebarPlanDrop.nearest([inFeature, tasks], to: NSPoint(x: 150, y: 101), staying: away), inFeature)
        XCTAssertNil(SidebarPlanDrop.nearest([inFeature, tasks], to: NSPoint(x: 150, y: 410), staying: away))
        // Just above the dragged row, the end of the feature right above it takes it on the indent's side; anywhere
        // else at its edges it stays.
        let own = NSRect(x: 0, y: 200, width: 200, height: 22)
        let featureEnd = SidebarPlanDrop(place: .feature("f1"), slot: .after("l1"), y: 223, x: inset + SidebarExpandedMetrics.nestIndent)
        let below = SidebarPlanDrop(place: .feature("f2"), slot: .first, y: 199, x: inset + SidebarExpandedMetrics.nestIndent)
        XCTAssertEqual(SidebarPlanDrop.nearest([featureEnd, below], to: NSPoint(x: 150, y: 223), staying: own), featureEnd)
        XCTAssertNil(SidebarPlanDrop.nearest([featureEnd, below], to: NSPoint(x: inset + 2, y: 223), staying: own), "left of the indent")
        XCTAssertNil(SidebarPlanDrop.nearest([featureEnd, below], to: NSPoint(x: 150, y: 199), staying: own), "just under it")

        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        sidebar.plan = try plan()
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertEqual(sidebar.taskPosition("export", after: nil), 0, "before Checkout, the first task the plan doesn't hold")
        XCTAssertEqual(sidebar.taskPosition("export", after: "checkout"), 1)
        XCTAssertEqual(sidebar.taskPosition("checkout", after: "last"), 2)
    }

    /// A folded feature has a dot for each line at any depth: a sub-task asking, an agent stopped at the user's step in
    /// a session under a to-do. Without a Lead row, the Lead's lines keep their place in the plan.
    func testAFoldedFeatureDotsEveryLineAndLeadLinesStayWithoutALead() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "t2", kind: .todo, title: "Pick the paper", by: .user, at: 1), to: .under("f1"))
        try plan.add(Plan.Line(id: "s2", kind: .session, title: "Last", by: .lead, at: 1, workspaceID: "last"), to: .under("t2"))
        try plan.add(Plan.Line(id: "u", kind: .step, title: "Check the proof", by: .lead, at: 1, isForUser: true), to: .under("s2"))
        var waiting = rows.filter { !$0.isLead }
        waiting[2] = row("fonts", index: 3, asks: true, parent: "Export")
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: waiting.map { info in
            var info = info
            info.planSteps = SidebarView.steps(in: plan)[info.id] ?? []
            return info
        })
        let dots = try XCTUnwrap(sidebar.contentDocumentView.subviews.lazy.compactMap { $0 as? SidebarFeatureDots }.first)
        // Export and its sub-task asking, the Lead's line, the to-do, Last's agent at the user's step.
        XCTAssertEqual(dots.dots, [.forUser, .forUser, .open, .open, .forUser])
        sidebar.toggleFeature("f1")
        let open = labels(sidebar)
        XCTAssertTrue(open.contains { $0.text == "Run the noon train" }, "the Lead's line, with no Lead row")
        let x = { (text: String) in open.first { $0.text == text }?.x ?? 0 }
        XCTAssertEqual(x("Last") - x("Checkout"), SidebarExpandedMetrics.nestIndent, "the session under the to-do lists in its feature")
    }

    /// A feature's ring counts its dots: done, a checked line and a task whose pull request merged or that closed; an
    /// archived task that didn't merge isn't done, so archiving the merged ones never takes the ring back.
    func testAFeaturesRingCountsMergedAndClosedTasksAsDone() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "f", kind: .feature, title: "Export", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "a", kind: .todo, title: "Pick the paper", by: .user, at: 1), to: .under("f"))
        try plan.add(Plan.Line(id: "b", kind: .todo, title: "Call the printer", by: .user, at: 1), to: .under("f"))
        try plan.add(Plan.Line(id: "c", kind: .session, title: "Checkout", by: .lead, at: 1, workspaceID: "checkout"), to: .under("f"))
        try plan.add(Plan.Line(id: "d", kind: .session, title: "Last", by: .lead, at: 1, workspaceID: "last"), to: .under("f"))
        try plan.add(Plan.Line(id: "e", kind: .session, title: "Gone", by: .lead, at: 1, workspaceID: "gone"), to: .under("f"))
        try plan.check("a", by: .user, at: 2)
        let merged = PRInfo(number: 7, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                            url: "u", additions: nil, deletions: nil, changedFiles: nil)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.featureFold = .init(open: "f", onScreen: nil)
        sidebar.update(profiles: [], workspaces: [row("checkout", index: 1, pr: merged), row("last", index: 4)])
        XCTAssertTrue(labels(sidebar).map(\.text).contains("3/5"), "the to-do, the merged task, the closed one")
        let archived = WorkspaceInfo(
            id: "last", index: 4, title: "Last", profileID: WorkspaceProfile.defaultID, isInactive: true, columnCount: 0, focusedColumn: 0,
            gitBranch: nil, notification: nil, isActive: false, columns: [], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil,
            blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        sidebar.update(profiles: [], workspaces: [row("checkout", index: 1, pr: merged), archived])
        XCTAssertTrue(labels(sidebar).map(\.text).contains("3/5"), "archived without a merge: not done")
    }

    /// A task's dot: amber or red as its row says, amber too while it asks the user, violet once its pull request merged
    /// whatever its row says first, else its mark's colour.
    func testATasksDot() throws {
        let merged = PRInfo(number: 7, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                            url: "u", additions: nil, deletions: nil, changedFiles: nil)
        let finished = SidebarRowSummary(mark: .finished, status: SidebarStatusLine(text: "Merged", tone: .neutral), trailing: nil)
        let failed = SidebarRowSummary(mark: .idle, status: SidebarStatusLine(text: "Conflict", tone: .error), trailing: nil)
        XCTAssertEqual(row("a", index: 1, pr: merged).featureDot(finished), .done, "merged, its turn ended since")
        XCTAssertEqual(row("a", index: 1).featureDot(finished), .resting)
        XCTAssertEqual(row("a", index: 1, asks: true).featureDot(finished), .forUser, "it asks the user")
        XCTAssertEqual(row("a", index: 1, pr: merged).featureDot(failed), .failed)
    }

    /// A folded feature keeps listing a task whose dot is amber or red, whatever made it so: a follow-up that handed it
    /// back to the user, a pull request whose checks failed.
    func testAFoldedFeatureKeepsItsAmberAndRedRows() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "s7", kind: .session, title: "Checkout", by: .lead, at: 1, workspaceID: "checkout"), to: .under("f1"))
        try plan.add(Plan.Line(id: "s8", kind: .session, title: "Last", by: .lead, at: 1, workspaceID: "last"), to: .under("f1"))
        let failed = PRInfo(number: 9, state: .open, isDraft: false, ciStatus: "FAILURE", checks: [], reviewDecision: nil, mergeable: nil,
                            url: "u", additions: nil, deletions: nil, changedFiles: nil)
        var infos = rows
        infos[1].followUp = .stopped("checks keep failing")
        infos[4] = row("last", index: 4, pr: failed)
        XCTAssertFalse(infos[1].asksUser || infos[4].asksUser, "neither asks the user")
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: infos)
        XCTAssertTrue(sidebar.foldedFeatures.contains("f1"))
        let texts = labels(sidebar).map(\.text)
        XCTAssertTrue(texts.contains("Checkout") && texts.contains("Last"), "\(texts)")
        XCTAssertFalse(texts.contains("Check the renders"), "the rest stays folded")
        let dots = sidebar.contentDocumentView.subviews.compactMap { ($0 as? SidebarFeatureDots)?.dots }
        XCTAssertEqual(dots, [[.forUser, .resting, .open, .forUser, .failed]])
    }

    /// Any count of steps fits the bar: the gap narrows, then goes.
    func testTheBarFitsAnyCountOfSteps() throws {
        let three = SidebarSegmentBar.spans(count: 3, width: 30)
        XCTAssertEqual(three[1].x - (three[0].x + three[0].width), SidebarSegmentBar.gap, accuracy: 0.001)
        let many = SidebarSegmentBar.spans(count: 40, width: SidebarSegmentBar.maxWidth)
        XCTAssertTrue(many.allSatisfy { $0.width > 0 })
        let last = try XCTUnwrap(many.last)
        XCTAssertLessThanOrEqual(last.x + last.width, SidebarSegmentBar.maxWidth + 0.001)
    }

    /// A planned session is a line, its title and Start, which hands the shell its id; VoiceOver says what it waits for
    /// while that line is unchecked.
    func testAPlannedSessionSaysWhatItWaitsForThenStarts() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "t1", kind: .todo, title: "Choose the offers", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "p1", kind: .session, title: "Pricing page", by: .lead, at: 1, after: "t1"), to: .top)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        var started: [String] = []
        sidebar.onStartTaskFromLine = { started.append($0) }
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        let spoken = { sidebar.contentDocumentView.subviews.compactMap { $0.accessibilityLabel() } }
        XCTAssertTrue(spoken().contains("Pricing page, After “Choose the offers”"))
        try plan.check("t1", by: .user, at: 2)
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertFalse(spoken().contains { $0.hasPrefix("Pricing page, After") }, "nothing to wait for")
        XCTAssertTrue(labels(sidebar).map(\.text).contains("Start"))
        let start = try XCTUnwrap(sidebar.contentDocumentView.subviews.first { $0.accessibilityLabel() == "Start “Pricing page”" })
        XCTAssertTrue(start.accessibilityPerformPress())
        XCTAssertEqual(started, ["p1"])
    }

    /// While the Lead island shows, the Lead's open lines leave its row; a checked one, which the island doesn't list,
    /// stays.
    func testTheIslandTakesTheLeadsLinesFromItsRow() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        var plan = try plan()
        try plan.add(Plan.Line(id: "z", kind: .lead, title: "Close the old tasks", by: .lead, at: 1), to: .top)
        try plan.check("z", by: .lead, at: 2)
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertTrue(labels(sidebar).map(\.text).contains("Run the noon train"))
        sidebar.leadLinesInIsland = true
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertFalse(labels(sidebar).map(\.text).contains("Run the noon train"))
        XCTAssertTrue(labels(sidebar).map(\.text).contains("Close the old tasks"))
    }

    /// One feature is open: the on-screen task's, or the one the user opened or folded while that task was on screen;
    /// another task on screen gives the list back to its own feature. A folded one has a dot for each line.
    func testOneFeatureIsOpenTheOnScreenTasksOrTheUsersPick() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "f2", kind: .feature, title: "Cart", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "s2", kind: .session, title: "Checkout", by: .lead, at: 1, workspaceID: "checkout"), to: .under("f2"))
        try plan.add(Plan.Line(id: "s3", kind: .session, title: "Fonts", by: .lead, at: 1, workspaceID: "fonts"), to: .under("s1"))
        try plan.check("s2", by: .user, at: 2)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        sidebar.plan = plan
        func show(onScreen: String?) {
            sidebar.update(profiles: [], workspaces: [
                row("lead", index: 0, lead: true), row("checkout", index: 1, active: onScreen == "checkout"),
                row("export", index: 2, asks: true), row("fonts", index: 3, active: onScreen == "fonts", parent: "Export"),
                row("last", index: 4, active: onScreen == "last")
            ])
        }
        func dots() -> [[SidebarFeatureDot]] { sidebar.contentDocumentView.subviews.compactMap { ($0 as? SidebarFeatureDots)?.dots } }
        show(onScreen: nil)
        XCTAssertEqual(sidebar.foldedFeatures, ["f1", "f2"], "nothing on screen")
        XCTAssertEqual(dots(), [[.forUser, .resting, .open], [.done]], "a task's sub-tasks have their dots, once; a checked line is done")
        show(onScreen: "fonts")
        XCTAssertEqual(sidebar.foldedFeatures, ["f2"], "a sub-task on screen opens its parent's feature")
        XCTAssertTrue(labels(sidebar).map(\.text).contains("0/3"), "its ring counts the dots: the sub-task's, not its own line")
        XCTAssertEqual(dots().count, 1)
        sidebar.toggleFeature("f2")
        XCTAssertEqual(sidebar.foldedFeatures, ["f1"], "one open at a time")
        XCTAssertTrue(labels(sidebar).map(\.text).contains("Fonts"), "the task on screen stays under its folded feature")
        show(onScreen: "fonts")
        XCTAssertEqual(sidebar.foldedFeatures, ["f1"], "the pick lasts while the same task is on screen")
        show(onScreen: "checkout")
        XCTAssertEqual(sidebar.foldedFeatures, ["f1"], "its own feature")
        show(onScreen: "fonts")
        XCTAssertEqual(sidebar.foldedFeatures, ["f2"], "the pick went with the task on screen then")
        show(onScreen: "checkout")
        sidebar.toggleFeature("f2")
        XCTAssertEqual(sidebar.foldedFeatures, ["f1", "f2"], "folded by the user")
        show(onScreen: "last")
        XCTAssertEqual(sidebar.foldedFeatures, ["f1", "f2"], "a task in no feature")

        show(onScreen: "fonts")
        sidebar.toggleFeature("f2")
        try plan.remove("f2", by: .user)
        sidebar.plan = plan
        show(onScreen: "fonts")
        XCTAssertEqual(sidebar.openFeatureID, "f1", "the picked feature is gone: the task's own opens")
    }

    /// A turn's end on a row hidden under a folded feature draws no check; in view, it does.
    func testATurnEndUnderAFoldDrawsNoCheck() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "s7", kind: .session, title: "Checkout", by: .lead, at: 1, workspaceID: "checkout"), to: .under("f1"))
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertTrue(sidebar.foldedFeatures.contains("f1"))
        sidebar.noteTurnEnded(workspaceIDs: ["checkout"])
        XCTAssertNil(sidebar.turnEndNotedAt["checkout"], "hidden under the fold")
        sidebar.toggleFeature("f1")
        sidebar.noteTurnEnded(workspaceIDs: ["checkout"])
        XCTAssertNotNil(sidebar.turnEndNotedAt["checkout"], "in view")
    }

    /// A planned session outside any feature, once started, lists its task with the tasks in no feature: no planned row
    /// stays in the plan.
    func testAStartedSessionOutsideAnyFeatureListsFirst() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "p9", kind: .session, title: "Ship the fix", by: .lead, at: 1), to: .top)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        let planned = { sidebar.builtPlanRows.contains { if case .plan(.planned(let line, _, _)) = $0.row { line.id == "p9" } else { false } } }
        let first = { sidebar.builtTaskRows.contains { if case .workspace(let info) = $0.row { info.id == "last" } else { false } } }
        XCTAssertTrue(planned())
        XCTAssertTrue(first(), "not in the plan yet")

        try plan.link("p9", toWorkspace: "last", by: .user)
        sidebar.plan = plan
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertFalse(planned(), "no planned row left")
        XCTAssertTrue(first(), "with the tasks in no feature")
        XCTAssertFalse(sidebar.inFeatureIDs.contains("last"))
    }

    /// A task the plan holds outside any feature lists with the tasks in no feature, in their order, the lines under its
    /// line under its row; on screen, its card offers Move to…, a menu of the features that puts it at the end of the one
    /// picked, and opens it.
    func testATaskInNoFeatureListsFirstAndMovesToAFeature() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "s9", kind: .session, title: "Last", by: .lead, at: 1, workspaceID: "last"), to: .top)
        try plan.add(Plan.Line(id: "p9", kind: .session, title: "Ship the fix", by: .lead, at: 1), to: .under("s9"))
        try plan.add(Plan.Line(id: "s10", kind: .session, title: "Gone", by: .lead, at: 1, workspaceID: "gone"), to: .under("s9"))
        try plan.add(Plan.Line(id: "p10", kind: .session, title: "Read the trace", by: .lead, at: 1), to: .under("s10"))
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 900))
        sidebar.isExpanded = true
        sidebar.plan = plan
        var moves: [(item: SidebarPlanDrag.Item, place: Plan.Place, slot: SidebarPlanSlot)] = []
        sidebar.onMovePlanItem = { item, place, slot in
            moves.append((item, place, slot))
            return true
        }
        sidebar.update(profiles: [], workspaces: rows)
        let listed = ["Tasks", "Checkout", "Last", "Ship the fix", "Read the trace", "Export PDF"]
        XCTAssertEqual(labels(sidebar).map(\.text).filter(listed.contains), listed, "the lines under Last's, a closed task's between, under its row")
        XCTAssertEqual(sidebar.inFeatureIDs, ["export"])
        let ship = try XCTUnwrap(sidebar.builtTaskRows.first {
            if case .plan(.planned(let line, _, _)) = $0.row { line.id == "p9" } else { false }
        }).frame
        let afterLast = try XCTUnwrap(SidebarPlanDrop.drops(
            for: .task(workspaceID: "checkout"), plan: sidebar.builtPlanRows, planTop: sidebar.planTop, tasks: sidebar.builtTaskRows,
            tasksTop: sidebar.tasksTop, in: plan, leadRow: true, underLead: sidebar.builtLeadLines
        ).drops.first { $0.place == .tasks && $0.after == "last" })
        XCTAssertLessThan(afterLast.y, ship.minY, "after Last's line too")
        let offer = "In no feature, move to a feature"
        let spoken = { sidebar.contentDocumentView.subviews.compactMap { $0.accessibilityLabel() } }
        XCTAssertFalse(spoken().contains(offer), "only on screen")

        var onScreen = rows
        onScreen[4] = row("last", index: 4, active: true)
        sidebar.update(profiles: [], workspaces: onScreen)
        XCTAssertTrue(spoken().contains(offer))
        let menu = sidebar.featureMenu(moving: "last")
        XCTAssertEqual(menu.items.map(\.title), ["Export PDF"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(moves.first?.item, .task(workspaceID: "last"))
        XCTAssertEqual(moves.first?.place, .under("f1"))
        XCTAssertEqual(moves.first?.slot, .last, "at its end, as the plan stands (SidebarPanelFlowTests)")
        XCTAssertEqual(sidebar.openFeatureID, "f1", "and it opens")

        sidebar.plan = Plan()
        sidebar.update(profiles: [], workspaces: onScreen)
        XCTAssertFalse(spoken().contains(offer), "no feature to go in")
        sidebar.plan = nil
        sidebar.update(profiles: [], workspaces: onScreen)
        XCTAssertFalse(spoken().contains(offer), "the day plan off")
    }

    func testAFeatureListsItsTasksAndLinesAndFolds() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.update(profiles: [], workspaces: rows)
        let before = labels(sidebar).map(\.text)
        XCTAssertLessThan(try XCTUnwrap(before.firstIndex(of: "Checkout")), try XCTUnwrap(before.firstIndex(of: "Export")))

        sidebar.plan = try plan()
        sidebar.update(profiles: [], workspaces: rows)
        let folded = labels(sidebar).map(\.text)
        XCTAssertFalse(folded.contains("Check the renders"), "nothing on screen: folded")
        XCTAssertTrue(folded.contains("Export") && folded.contains("Fonts"), "a task asking the user stays, with its sub-task")

        sidebar.toggleFeature("f1")
        let shown = labels(sidebar)
        let order = ["Lead", "Run the noon train", "Tasks", "Checkout", "Last", "Export PDF", "Export", "Check the renders", "Reply to the printer"]
        XCTAssertEqual(shown.map(\.text).filter(order.contains), order, "one list: the tasks in no feature first")
        XCTAssertFalse(shown.contains { $0.text == "Plan" })
        let x = { (text: String) in shown.first { $0.text == text }?.x ?? 0 }
        XCTAssertEqual(x("Export") - x("Checkout"), SidebarExpandedMetrics.nestIndent, "the feature's task sits under it")
        XCTAssertEqual(x("Fonts") - x("Checkout"), SidebarExpandedMetrics.nestIndent * 2, "and its sub-task under that")
        XCTAssertEqual(x("Run the noon train") - x("Lead"), SidebarExpandedMetrics.nestIndent, "the Lead's line under its row")
        XCTAssertTrue(sidebar.inFeatureIDs == ["export"], "it doesn't drag among the tasks")
        // Checkout dropped below Last, the last of the tasks that drag, lands below it in the store too: past Export.
        XCTAssertEqual(sidebar.storePosition(1, draggedID: "checkout"), 2)

        sidebar.plan = nil
        sidebar.update(profiles: [], workspaces: rows)
        XCTAssertEqual(labels(sidebar).map(\.text), before)
    }

    /// In the plan's list, a task's row is one line, its sub-tasks' too, with its steps' bar in the time's place; it
    /// opens on screen, once it says something in amber, or with something under its line. A planned session is a line
    /// as tall: VoiceOver still says what it waits for.
    func testThePlansTasksAndPlannedSessionsTakeOneLine() throws {
        var plan = try plan()
        try plan.add(Plan.Line(id: "s2", kind: .session, title: "Last", by: .lead, at: 1, workspaceID: "last"), to: .under("f1"))
        try plan.add(Plan.Line(id: "a", kind: .step, title: "Reproduce", by: .agent, at: 1), to: .under("s2"))
        try plan.add(Plan.Line(id: "b", kind: .step, title: "Check the render", by: .agent, at: 1, isForUser: true), to: .under("s2"))
        try plan.add(Plan.Line(id: "p", kind: .session, title: "Pricing page", by: .lead, at: 1, after: "l1"), to: .under("f1"))
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        func show(_ infos: [WorkspaceInfo]) {
            sidebar.plan = plan
            sidebar.featureFold = .init(open: "f1", onScreen: nil)
            sidebar.update(profiles: [], workspaces: infos.map { info in
                var info = info
                info.planSteps = SidebarView.steps(in: plan)[info.id] ?? []
                return info
            })
        }
        func frame(_ id: String) -> NSRect? {
            (sidebar.builtPlanRows + sidebar.builtTaskRows).first { built in
                if case .workspace(let info) = built.row { info.id == id } else { false }
            }?.frame
        }
        func height(_ id: String) -> CGFloat? { frame(id)?.height }
        let oneLine = SidebarExpandedMetrics.compactRowHeight
        show(rows)
        XCTAssertEqual(height("fonts"), oneLine, "a feature's sub-task")
        XCTAssertEqual(height("last"), oneLine, "a feature's task at its agent's step")
        let last = try XCTUnwrap(frame("last"))
        XCTAssertTrue(sidebar.contentDocumentView.subviews.contains { $0 is SidebarSegmentBar && last.contains($0.frame) }, "with its steps' bar")
        let spoken = sidebar.contentDocumentView.subviews.compactMap { $0.accessibilityLabel() }
        XCTAssertTrue(spoken.contains("Last, session, Next · Reproduce"), "its title says its line")
        XCTAssertGreaterThan(try XCTUnwrap(height("export")), oneLine, "asking the user")
        XCTAssertEqual(height("checkout"), oneLine, "a task in no feature")
        let planned = try XCTUnwrap(sidebar.builtPlanRows.lazy.compactMap { built -> (row: SidebarPlanRowRenderer.Row, height: CGFloat)? in
            if case .plan(let row) = built.row, case .planned = row { (row, built.frame.height) } else { nil }
        }.first)
        XCTAssertEqual(planned.height, oneLine, "as tall as the task it becomes")
        XCTAssertEqual(SidebarPlanRowRenderer.height(of: planned.row), planned.height, "the list counts it as built")
        XCTAssertFalse(labels(sidebar).map(\.text).contains("After “Check the renders” · "))
        XCTAssertTrue(sidebar.contentDocumentView.subviews.contains { $0.accessibilityLabel() == "Pricing page, After “Check the renders”" })

        var handedBack = rows
        handedBack[4].followUp = .stopped("checks keep failing")
        show(handedBack)
        XCTAssertGreaterThan(try XCTUnwrap(height("last")), oneLine, "its follow-up hands it to the user")
        var offered = rows
        offered[4].frontPill = "Unsaved draft"
        show(offered)
        XCTAssertGreaterThan(try XCTUnwrap(height("last")), oneLine, "something under its line")
        func agent(_ status: AgentStatus) -> ColumnInfo {
            ColumnInfo(
                index: 0, processName: "claude", abbreviatedCwd: "~/app", isFocused: false, isWebView: false, webTitle: nil,
                terminalTitle: nil, agentStatus: status, isEditor: false, editorFileName: nil
            )
        }
        var (quiet, circling, asking) = (agent(.working), agent(.working), agent(.idle))
        quiet.quietFor = "20m"
        circling.circling = .hung(count: 3)
        asking.missionQuestion = SidebarMissionQuestion(questionID: "q", parentTitle: "Lead", text: "Which date?", handOff: nil)
        for (column, why) in [(quiet, "gone quiet"), (circling, "maybe going in circles"), (asking, "asking the agent that started it")] {
            var infos = rows
            infos[4] = row("last", index: 4, column: column)
            show(infos)
            XCTAssertGreaterThan(try XCTUnwrap(height("last")), oneLine, why)
        }
        try plan.check("a", by: .agent, at: 2)
        show(rows)
        XCTAssertGreaterThan(try XCTUnwrap(height("last")), oneLine, "stopped at the user's step")
        var selected = rows
        selected[3] = row("fonts", index: 3, active: true, parent: "Export")
        show(selected)
        XCTAssertGreaterThan(try XCTUnwrap(height("fonts")), oneLine, "on screen")
    }

    /// A task's steps: an unselected row says its current step, a step for the user turns it amber, and the selected
    /// row lists them.
    func testARowSaysItsCurrentStepAndTheSelectedOneListsThem() throws {
        let steps = [
            SidebarPlanStep(title: "Reproduce", isDone: true, isForUser: false),
            SidebarPlanStep(title: "Fix the height", isDone: false, isForUser: false),
            SidebarPlanStep(title: "Check the render", isDone: false, isForUser: true)
        ]
        var idle = row("checkout", index: 1)
        idle.planSteps = steps
        XCTAssertEqual(idle.rowSummary.status.text, "Next · Fix the height")
        XCTAssertTrue(idle.rowSummary.isPlanStep)
        idle.planSteps = [steps[0], steps[2]]
        XCTAssertEqual(idle.rowSummary.status, SidebarStatusLine(text: "Needs you · Check the render", tone: .needsYou))
        XCTAssertEqual(idle.rowSummary.mark, .needsYou)
        XCTAssertTrue(idle.rowSummary(includesNextStep: false).isPlanStep, "a full row says its step too")
        XCTAssertTrue(idle.asksUser, "the fold, the rail and the archived list keep it")
        var merged = row("checkout", index: 1, pr: PRInfo(number: 7, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil,
                                                          mergeable: nil, url: "u", additions: nil, deletions: nil, changedFiles: nil))
        merged.planSteps = idle.planSteps
        XCTAssertNotEqual(merged.rowSummary.mark, .needsYou, "merged, the step left unticked no longer stops it")
        XCTAssertFalse(merged.asksUser)
        var withNext = row("checkout", index: 1, next: "Ship it")
        withNext.planSteps = [steps[0], steps[1]]
        XCTAssertTrue(TaskPreviewCard.statusAndNext(withNext) == ("Next · Fix the height", ""), "the preview says Next once")
        var working = row("export", index: 2)
        working = WorkspaceInfo(
            id: "export", index: 2, title: "Export", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 1,
            focusedColumn: 0, gitBranch: "feat/export", notification: nil, isActive: false,
            columns: [ColumnInfo(index: 0, processName: "claude", abbreviatedCwd: "~/app", isFocused: false, isWebView: false, webTitle: nil,
                                 terminalTitle: nil, agentStatus: .working, isEditor: false, editorFileName: nil)],
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        working.planSteps = [steps[2]]
        XCTAssertEqual(working.rowSummary.status.text, "Working", "the user's step isn't the agent's")
        XCTAssertGreaterThan(SidebarCardLayout(workspace: working, sidebarWidth: 300, now: Date()).segmentsWidth, 0, "the bar stays while it works")
        working.planSteps = [steps[1]]
        XCTAssertEqual(working.rowSummary.status.text, "Fix the height")
        XCTAssertEqual(working.rowSummary.statusAlone, "Working · Fix the height", "where no bar shows")
        working.planSteps = [SidebarPlanStep(title: "Cut the images at the bottom of each page so none spills over", isDone: false, isForUser: false)]
        let long = SidebarCardLayout(workspace: working, sidebarWidth: 244, now: Date())
        XCTAssertGreaterThan(long.segmentsWidth, 0)
        XCTAssertFalse(long.statusBelowStep, "a long step keeps the bar beside the badge, as on its neighbours")

        var plan = Plan()
        try plan.add(Plan.Line(id: "s1", kind: .session, title: "Checkout", by: .lead, at: 1, workspaceID: "checkout"), to: .top)
        try plan.add(Plan.Line(id: "a", kind: .step, title: "Reproduce", by: .agent, at: 1), to: .under("s1"))
        try plan.add(Plan.Line(id: "b", kind: .step, title: "Fix the height", by: .agent, at: 1), to: .under("s1"))
        try plan.check("a", by: .agent, at: 2)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.isExpanded = true
        sidebar.plan = plan
        // As the shell fills them.
        let withSteps = { (infos: [WorkspaceInfo]) in
            infos.map { info in
                var info = info
                info.planSteps = SidebarView.steps(in: plan)[info.id] ?? []
                return info
            }
        }
        sidebar.update(profiles: [], workspaces: withSteps(rows))
        XCTAssertTrue(sidebar.contentDocumentView.subviews.contains { $0.accessibilityLabel() == "Checkout, session, Next · Fix the height" })
        XCTAssertFalse(labels(sidebar).map(\.text).contains("✓ 1 done"), "only the selected row lists its steps")
        var selected = rows
        selected[1] = WorkspaceInfo(
            id: "checkout", index: 1, title: "Checkout", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 1,
            focusedColumn: 0, gitBranch: "feat/checkout", notification: nil, isActive: true, columns: rows[1].columns, prInfo: nil,
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        sidebar.update(profiles: [], workspaces: withSteps(selected))
        let texts = labels(sidebar).map(\.text)
        XCTAssertLessThan(try XCTUnwrap(texts.firstIndex(of: "✓ 1 done")), try XCTUnwrap(texts.lastIndex(of: "Fix the height")))
    }
}
