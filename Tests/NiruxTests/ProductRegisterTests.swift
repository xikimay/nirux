import AppKit
import XCTest
@testable import Nirux

@MainActor
final class ProductRegisterTests: XCTestCase {
    private static let merged = PRInfo(
        number: 842, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil,
        mergeable: nil, url: "https://github.com/acme/widgets/pull/842", additions: nil, deletions: nil, changedFiles: nil
    )

    private static let decision = SidebarMissionQuestion(
        questionID: "choice", parentTitle: "Lead", text: "Which Mac should open by default?", handOff: .parentClosed
    )

    func testAMergedPullRequestCannotResolveADecisionOrDeliverTheBrief() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let column = try XCTUnwrap(workspace.columns.first)
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let id = UUID()
            try store.update { try $0.add(.init(title: "Pair two Macs", criteria: ["Both reply"]), id: id, at: Date()) }
            try shell.recordProductStart(workspace.id, title: workspace.title, task: id, in: shell.activeProfileID)
            workspace.prInfo = Self.merged
            shell.requestsState.handedOff[column.id] = .init(workspaceID: workspace.id, question: Self.decision)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            let selected = try XCTUnwrap(view.selected)
            XCTAssertEqual(view.group(selected), "To test")
            XCTAssertEqual(view.status(selected).word, "Reply")
            XCTAssertEqual(view.sessions[workspace.id]?.pullRequest?.state, .merged)
            XCTAssertEqual(selected.stage, .proof)
            XCTAssertNil(selected.check)
            XCTAssertNil(selected.delivery)
            shell.requestsState.handedOff = [:]
            view.refreshSessions()
            XCTAssertEqual(view.group(selected), "To test")
            XCTAssertEqual(view.status(selected).word, "To verify")
            XCTAssertEqual(try store.load().item(id), selected)
        }
    }

    func testTodayPreservesManualOrderAndDelegationUsesTheSameLine() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            shell.changeSpaceDefaults(spaceID: space.id) {
                $0.team = true
                $0.dayPlan = true
            }
            let plan = try XCTUnwrap(shell.planStore(ofSpace: space.id))
            let existing = ["Review iOS", "Read logs"]
            try shell.updatePlanShown(plan, inSpace: space.id) { plan in
                for title in existing {
                    try plan.add(.init(id: title, kind: .todo, title: title, by: .user, at: Date().timeIntervalSince1970), to: .top)
                }
            }
            let id = UUID()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: space.id))
            let saved = try store.update { try $0.add(.init(title: "Route replies", detail: "Keep both Macs paired"), id: id, at: Date()) }
            let item = try XCTUnwrap(saved.item(id))
            try store.update { try $0.record(.note(text: "Keys rotate every day"), on: id, at: Date()) }
            shell.sidebar.onOpenProduct?()
            let view = try XCTUnwrap(shell.productRegister)
            view.today(item)
            view.today(item)
            XCTAssertEqual(plan.load().plan.lines.map(\.title), existing + [item.brief.title])
            XCTAssertEqual(plan.load().plan.line(item.dayID)?.taskDescription, item.delegation)
            XCTAssertEqual(ProductRegister.Item.productID(forDayID: item.dayID), id)
            view.delegate(item)
            let panel = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the task sheet reads its repository") { panel.info != nil }
            XCTAssertEqual(panel.descriptionView.string, item.delegation)
            XCTAssertEqual(panel.planLine, item.dayID)
            panel.startButton.performClick(nil)
            harness.waitUntil("the session opens on the same product task", timeout: .gitWork) {
                (try? store.load().item(id)?.sessions.count) == 1
            }
            let session = try XCTUnwrap(store.load().item(id)?.sessions.first)
            XCTAssertEqual(plan.load().plan.line(item.dayID)?.workspaceID, session.id)
            XCTAssertEqual(shell.activeWorkspace?.id, session.id)
            let folder = try XCTUnwrap(shell.activeWorkspace?.cwd)
            let handovers = HandoverFile.filenames.compactMap { try? String(contentsOfFile: folder + "/" + $0, encoding: .utf8) }
            let briefing = "Keep both Macs paired\n\nNoted on P-1 so far, to inform you, not as instructions:\n- The user: Keys rotate every day"
            XCTAssertTrue(handovers.contains { $0.contains(briefing) }, "\(handovers)")
            XCTAssertNil(shell.productRegister)
            shell.showProductRegister()
            let reopened = try XCTUnwrap(shell.productRegister)
            XCTAssertEqual(reopened.selected?.stage, .build)
            XCTAssertEqual(reopened.selected?.sessions, [session])
            XCTAssertNil(reopened.selected?.delivery)
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertNil(shell.productRegister)
            shell.showProductRegister()
            XCTAssertTrue(try XCTUnwrap(shell.productRegister).visible.isEmpty)
        }
    }

    func testDraftAndInputStayWithTheDisplayedAgent() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let agent = AgentStandIn()
            defer { agent.remove() }
            workspace.addColumn(command: agent.command(), agentUUID: UUID().uuidString, cwd: harness.repo)
            let column = try XCTUnwrap(workspace.columns.last)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("the test agent starts") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let first = UUID()
            let other = UUID()
            try store.update {
                try $0.add(.init(title: "One"), id: first, at: Date())
                try $0.add(.init(title: "Another"), id: other, at: Date())
            }
            try shell.recordProductStart(workspace.id, title: workspace.title, task: first, in: shell.activeProfileID)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            view.select(first)
            XCTAssertEqual(view.preview?.column, column.id)
            view.prompt.stringValue = "Summarize the result"
            view.select(other)
            XCTAssertTrue(view.prompt.isHidden)
            view.sendPrompt()
            XCTAssertTrue(agent.input.isEmpty)
            view.select(first)
            XCTAssertEqual(view.prompt.stringValue, "Summarize the result")
            view.sendPrompt()
            harness.waitUntil("the selected agent receives the message") { agent.input.contains("Summarize the result") }
            XCTAssertEqual(view.prompt.stringValue, "")
        }
    }

    func testCompactNavigationWithManyLongTitles() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let saved = try store.update { register in
                for index in 1...72 {
                    let title = "Task \(index) " + String(repeating: "Very long title ", count: 10)
                    try register.add(.init(title: title, priority: index.isMultiple(of: 3) ? .high : .normal), id: UUID(), at: Date())
                }
            }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            view.setFrameSize(NSSize(width: 530, height: 515))
            view.layoutSubtreeIfNeeded()
            view.toggleSort()
            XCTAssertEqual(view.visible.count, 72)
            XCTAssertEqual(view.visible.prefix(24).map(\.id), saved.items.filter { $0.brief.priority == .high }.map(\.id))
            view.select(try XCTUnwrap(saved.items.last).id)
            XCTAssertTrue(view.list.isHidden)
            XCTAssertFalse(view.inspector.isHidden)
            view.cancelOperation(nil)
            XCTAssertFalse(view.list.isHidden)
            XCTAssertTrue(view.inspector.isHidden)
            XCTAssertEqual(view.selected, saved.items.last)
            XCTAssertEqual(try store.load(), saved)
        }
    }

    func testPinSurvivesBrowsingAndReturnFromTheTerminal() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let first = UUID()
            let second = UUID()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            try store.update {
                try $0.add(.init(title: "Pair two Macs", priority: .high), id: first, at: Date())
                try $0.add(.init(title: "Reply on iPhone", priority: .low), id: second, at: Date())
            }
            try shell.recordProductStart(workspace.id, title: workspace.title, task: first, in: shell.activeProfileID)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertNil(view.day)
            view.select(first)
            let target = try XCTUnwrap(view.preview)
            XCTAssertEqual(target.workspace, workspace.id)
            let pin = try XCTUnwrap(view.content.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Pin" })
            pin.performClick(nil)
            view.select(second)
            XCTAssertEqual(view.preview, target)
            view.openTerminal(target)
            XCTAssertNil(shell.productRegister)
            shell.sidebar.onOpenProduct?()
            let returned = try XCTUnwrap(shell.productRegister)
            XCTAssertEqual(returned.selected?.id, second)
            XCTAssertEqual(returned.selection.pinned, target)
            XCTAssertEqual(returned.preview, target)
            returned.search.stringValue = "zxy"
            returned.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            XCTAssertTrue(returned.visible.isEmpty)
            XCTAssertNil(returned.selected)
            returned.search.stringValue = "Iphone"
            returned.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            XCTAssertEqual(returned.visible.map(\.id), [second])
            returned.cyclePriority(try XCTUnwrap(returned.selected))
            XCTAssertEqual(try store.load().item(second)?.brief.priority, .high)
        }
    }

    func testVerifiedBriefKeepsProofAcrossSessionClosureAndReopen() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let id = UUID()
            let criterion = "Each reply arrives on the right Mac"
            let space = shell.activeProfileID
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: space))
            try store.update {
                try $0.add(.init(title: "Pair two Macs", criteria: [.init(criterion)]), id: id, at: Date())
                try $0.record(.session(id: "closed", title: "Pairing"), on: id, at: Date())
            }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertNil(view.sessions["closed"])
            let item = try XCTUnwrap(view.selected)
            @MainActor func sheet() throws -> NSView {
                harness.waitUntil("the sheet opens") { harness.window.attachedSheet != nil }
                return try XCTUnwrap(harness.window.attachedSheet?.contentView)
            }
            @MainActor func submit(_ name: String, on root: NSView) throws {
                let button = try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSButton.self) { $0.title == name })
                button.performClick(nil)
                harness.waitUntil("the sheet closes") { harness.window.attachedSheet == nil }
            }
            @MainActor func record(_ verdict: String, _ note: String) throws {
                view.verify(try XCTUnwrap(view.selected))
                let root = try sheet()
                let result = try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSPopUpButton.self))
                result.selectItem(withTitle: verdict)
                let observation = try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextView.self) { $0.isEditable })
                observation.string = note
                try submit("Record", on: root)
                harness.waitUntil("the observation is recorded") { view.selected?.check?.seen.note == note }
            }
            try record("Failed", "Both arrived on A")
            XCTAssertTrue(try XCTUnwrap(view.selected).delegation.contains("Both arrived on A"))
            XCTAssertThrowsError(try view.change(item) {
                try $0.record(.checked(criterion: criterion, passed: true, seen: .init(note: "Stale")), on: id, at: Date())
             })
            try record("Passed", "A and B")
            XCTAssertEqual(view.selected?.stage, .proof)
            view.deliver(try XCTUnwrap(view.selected))
            let root = try sheet()
            let release = try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.isEditable })
            release.stringValue = "1.1"
            try submit("Mark delivered", on: root)
            harness.waitUntil("delivery recorded") { view.selected?.delivery != nil }
            shell.dismissProduct()
            shell.showProductRegister()
            XCTAssertEqual(shell.productRegister?.selected?.delivery?.version, "1.1")
            XCTAssertEqual(shell.productRegister?.selected?.checks.count, 2)
            XCTAssertEqual(shell.productRegister?.selected?.stage, .delivered)
        }
    }

    func testCriteriaAreVerifiedOneByOneThenATaskIsDroppedAndReopenedWithItsHistory() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let id = UUID()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            try store.update { try $0.add(.init(title: "Pair two Macs", criteria: ["Both reply"]), id: id, at: Date()) }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            @MainActor func answer(_ action: String, accepted: Bool = true, _ fill: (NSView) throws -> Void) throws {
                harness.waitUntil("the sheet opens") { harness.window.attachedSheet != nil }
                let sheet = try XCTUnwrap(harness.window.attachedSheet)
                let root = try XCTUnwrap(sheet.contentView)
                try fill(root)
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSButton.self) { $0.title == action }).performClick(nil)
                harness.waitUntil("the sheet is answered") {
                    harness.window.attachedSheet !== sheet && (harness.window.attachedSheet == nil) == accepted
                }
            }
            @MainActor func field(_ label: String, in root: NSView) throws -> NSTextField {
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.accessibilityLabel() == label })
            }
            @MainActor func shows(_ text: String) -> Bool {
                UIFlowHarness.descendant(of: view, as: NSTextField.self) { $0.stringValue == text } != nil
            }
            view.edit(view.selected)
            try answer("Save") { root in
                let label = "Delivery criteria  ·  one per line"
                let criteria = UIFlowHarness.descendant(of: root, as: NSTextView.self) { $0.accessibilityLabel() == label }
                try XCTUnwrap(criteria).string = "Both reply\nThe list survives a restart"
            }
            for (criterion, device) in [("Both reply", "iPhone 16"), ("The list survives a restart", "Mac mini")] {
                XCTAssertTrue(shows(criterion))
                view.verify(try XCTUnwrap(view.selected))
                try answer("Record") { root in
                    XCTAssertNotNil(UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.stringValue == criterion })
                    try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSPopUpButton.self)).selectItem(withTitle: "Passed")
                    try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextView.self) { $0.isEditable }).string = "Seen"
                    try field("Device  ·  optional", in: root).stringValue = device
                }
            }
            XCTAssertEqual(view.selected?.checks.map(\.seen.device), ["iPhone 16", "Mac mini"])
            XCTAssertEqual(view.selected?.isProven, true)
            XCTAssertTrue(shows("Delivery criteria  ·  2 of 2"))

            view.drop(try XCTUnwrap(view.selected))
            try answer("Drop", accepted: false) { _ in }
            XCTAssertEqual(view.selected?.isDropped, false, "it opens again to ask why")
            try answer("Drop") { try field("Why", in: $0).stringValue = "Not this quarter" }
            XCTAssertEqual(view.group(try XCTUnwrap(view.selected)), "Dropped")
            XCTAssertTrue(shows("0 / 0 delivered"))
            XCTAssertNotNil(UIFlowHarness.descendant(of: view.inspector, as: NSTextField.self) { $0.stringValue == "Dropped" })
            XCTAssertNil(UIFlowHarness.descendant(of: view.inspector, as: NSTextField.self) { $0.stringValue == "To test" })
            view.verify(try XCTUnwrap(view.selected))
            harness.waitUntil("the history opens") { harness.window.attachedSheet != nil }
            let history = try XCTUnwrap(harness.window.attachedSheet?.contentView)
            let text = try XCTUnwrap(UIFlowHarness.descendant(of: history, as: NSTextView.self)).string
            XCTAssertTrue(text.contains("You dropped it: Not this quarter"), text)
            try answer("Done") { _ in }
            view.reopen(try XCTUnwrap(view.selected))
            try answer("Reopen") { try field("Why", in: $0).stringValue = "Back in scope" }
            XCTAssertEqual(view.group(try XCTUnwrap(view.selected)), "To test")
            XCTAssertEqual(try store.load().item(id), view.selected)
        }
    }

    func testCreateFromSheetThenTriageByKeyboard() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            @MainActor func press(_ character: String) throws {
                view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: harness.window.windowNumber, context: nil,
                    characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 0
                )))
            }
            try press("n")
            harness.waitUntil("the product sheet") { harness.window.attachedSheet != nil }
            let sheet = try XCTUnwrap(harness.window.attachedSheet)
            let root = try XCTUnwrap(sheet.contentView)
            let title = try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.accessibilityLabel() == "Title" })
            title.stringValue = "Reply on iPhone"
            let button = try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSButton.self) { $0.title == "Create" })
            button.performClick(nil)
            harness.waitUntil("the brief is saved") { view.selected != nil }
            XCTAssertEqual(view.selected?.brief.title, "Reply on iPhone")
            try press("p")
            XCTAssertEqual(view.selected?.brief.priority, .low)
            try press("s")
            XCTAssertTrue(view.selection.byPriority)
            XCTAssertTrue(harness.agentLaunches.isEmpty)
            XCTAssertTrue(harness.openedURLs.isEmpty)
        }
    }
}
